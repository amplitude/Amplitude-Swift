//
//  BaseEventTests.swift
//
//
//  Created by Marvin Liu on 11/23/22.
//

import XCTest

@testable import AmplitudeSwift

// swiftlint:disable force_cast
final class BaseEventTests: XCTestCase {

    func testQueuedEventRoundTripRetainsNestedNullsAndOmissions() throws {
        let original = """
            {
                "event_type": "Fixture",
                "event_properties": {
                    "object": {"explicit": null},
                    "array": [null, {"explicit": null}, [false, null]]
                }
            }
            """

        let event = try BaseEvent.fromString(jsonString: original)
        let encoded = try event.encodedJSONString()
        let upload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [String: Any])
        let properties = try XCTUnwrap(upload["event_properties"] as? [String: Any])
        let object = try XCTUnwrap(properties["object"] as? [String: Any])
        let array = try XCTUnwrap(properties["array"] as? [Any])

        XCTAssertTrue(object["explicit"] is NSNull)
        XCTAssertNil(object["omitted"])
        XCTAssertEqual(array.count, 3)
        XCTAssertTrue(array.first is NSNull)
        let nestedObject = try XCTUnwrap(array.dropFirst().first as? [String: Any])
        XCTAssertTrue(nestedObject["explicit"] is NSNull)
        XCTAssertNil(nestedObject["omitted"])
        let nestedArray = try XCTUnwrap(array.last as? [Any])
        XCTAssertEqual(nestedArray.first as? Bool, false)
        XCTAssertTrue(nestedArray.last is NSNull)
    }
    func testToString() {
        let eventProperties: [String: Any] = [
            "integer": 1,
            "string": "stringValue",
            "array": [1, 2, 3],
            "int64": 1 as Int64,
            "int32": 1 as Int32,
            "cgfloat": 3.14 as CGFloat,
            "double": 3.14 as Double,
            "decimal": 3.14 as Decimal,
            "decimalnumber": 3.14 as NSDecimalNumber,
            "bool": true,
            "numberbool": true as NSNumber,
            "dict": ["a": 1, "b": 2, "c": "d"],
            "embeddedArray": ["a": [1, 2, 3]],
            "embeddedDict": [1, 2, ["a": 3]],
            "array2": ["a", 1, 2, "b"],
            "nestedarray": [[["a": ["b": 1]]]],
            "nesteddictionary": ["a": ["b": [[1]]]],
        ]
        let baseEvent = BaseEvent(
            plan: Plan(
                branch: "test-branch",
                source: "test-source",
                version: "test-version",
                versionId: "test-version-id"
            ),
            ingestionMetadata: IngestionMetadata(
                sourceName: "test-source-name",
                sourceVersion: "test-source-version"
            ),
            eventType: "test",
            eventProperties: eventProperties as [String: Any])

        let baseEventData = baseEvent.toString().data(using: .utf8)!
        let baseEventDict =
            try? JSONSerialization.jsonObject(with: baseEventData, options: .mutableContainers) as? [String: AnyObject]
        XCTAssertEqual(
            baseEventDict!["event_type"] as! String,
            "test"
        )
        XCTAssertEqual(baseEventDict!["event_properties"] as! NSDictionary, eventProperties as NSDictionary)
        XCTAssertEqual(
            baseEventDict!["event_properties"]!["numberbool"],
            true as NSNumber
        )
        XCTAssertEqual(
            baseEventDict!["event_properties"]!["integer" as NSString] as! Int,
            1
        )
        XCTAssertEqual(
            baseEventDict!["event_properties"]!["int32" as NSString] as! Int32,
            1
        )
        XCTAssertEqual(
            baseEventDict!["event_properties"]!["int64" as NSString] as! Int64,
            1
        )
        XCTAssertEqual(
            baseEventDict!["event_properties"]!["cgfloat" as NSString] as! CGFloat,
            3.14
        )
        XCTAssertEqual(
            baseEventDict!["event_properties"]!["double" as NSString] as! Double,
            3.14
        )
        XCTAssertEqual(
            Decimal(baseEventDict!["event_properties"]!["decimal" as NSString] as! Double),
            Decimal(3.14)
        )
        XCTAssertEqual(
            baseEventDict!["event_properties"]!["string" as NSString] as! String,
            "stringValue"
        )
        XCTAssertEqual(
            baseEventDict!["event_properties"]!["array" as NSString] as! Array,
            [1, 2, 3]
        )
        XCTAssertEqual(
            baseEventDict!["plan"]!["branch" as NSString] as! String,
            "test-branch"
        )
        XCTAssertEqual(
            baseEventDict!["plan"]!["source" as NSString] as! String,
            "test-source"
        )
        XCTAssertEqual(
            baseEventDict!["plan"]!["version" as NSString] as! String,
            "test-version"
        )
        XCTAssertEqual(
            baseEventDict!["plan"]!["versionId" as NSString] as! String,
            "test-version-id"
        )
        XCTAssertEqual(
            baseEventDict!["ingestion_metadata"]!["source_name" as NSString] as! String,
            "test-source-name"
        )
        XCTAssertEqual(
            baseEventDict!["ingestion_metadata"]!["source_version" as NSString] as! String,
            "test-source-version"
        )
        XCTAssertEqual((baseEventDict!["event_properties"]!["nestedarray" as NSString] as! NSArray),
                       [[["a": ["b": 1]]]])
        XCTAssertEqual((baseEventDict!["event_properties"]!["nesteddictionary" as NSString] as! NSDictionary),
                       ["a": ["b": [[1]]]])
    }

    func testToString_withNilValues() {
        let baseEvent = BaseEvent(
            platform: nil,
            eventType: "test",
            eventProperties: [
                "integer": 1,
                "string": nil,
                "array": nil,
            ] as [String: Any?] as [String: Any]
        )

        let baseEventData = baseEvent.toString().data(using: .utf8)!
        let baseEventDict =
            try? JSONSerialization.jsonObject(with: baseEventData, options: .mutableContainers) as? [String: AnyObject]
        XCTAssertEqual(
            baseEventDict!["event_type"] as! String,
            "test"
        )
        XCTAssertEqual(
            baseEventDict!["platform"] as? String?,
            nil
        )
        XCTAssertEqual(
            baseEventDict!["event_properties"]!["integer" as NSString] as! Int,
            1
        )
        XCTAssertEqual(
            baseEventDict!["event_properties"]!["string" as NSString] as? String,
            nil
        )
        XCTAssertEqual(
            baseEventDict!["event_properties"]!["array" as NSString] as? [Double],
            nil
        )
    }

    func testFromString() {
        let eventString = """
            {
                "event_type": "test",
                "user_id": "test-user",
                "device_id": "test-device",
                "time": 1670030478000,
                "event_properties": {
                    "integer": 1,
                    "string": "stringValue",
                    "array": [1, 2, 3],
                    "nestedarray": [[{"a": {"b": 1}}]],
                    "nesteddictionary": {"a": {"b": [[1]]}},
                },
                "plan": {
                    "branch": "test-branch",
                    "source": "test-source",
                    "version": "test-version",
                    "versionId": "test-version-id",
                },
                "ingestion_metadata": {
                    "source_name": "test-source-name",
                    "source_version": "test-source-version"
                }
            }
            """

        let event = try? BaseEvent.fromString(jsonString: eventString)
        XCTAssertEqual(event?.eventType, "test")
        XCTAssertEqual(event?.userId, "test-user")
        XCTAssertEqual(event?.deviceId, "test-device")
        XCTAssertEqual(event?.timestamp, 1_670_030_478_000)
        XCTAssertEqual(
            event?.eventProperties!["integer"] as! Int,
            1
        )
        XCTAssertEqual(
            event?.eventProperties!["string"] as! String,
            "stringValue"
        )
        XCTAssertEqual(
            event?.eventProperties!["array"] as! [Double],
            [1, 2, 3]
        )
        XCTAssertEqual(
            event?.eventProperties!["nestedarray"] as! NSArray,
            [[["a": ["b": 1]]]]
        )
        XCTAssertEqual(
            event?.eventProperties!["nesteddictionary"] as! NSDictionary,
            ["a": ["b": [[1]]]]
        )

        XCTAssertEqual(
            event?.plan?.branch,
            "test-branch"
        )
        XCTAssertEqual(
            event?.plan?.source,
            "test-source"
        )
        XCTAssertEqual(
            event?.plan?.version,
            "test-version"
        )
        XCTAssertEqual(
            event?.plan?.versionId,
            "test-version-id"
        )
        XCTAssertEqual(
            event?.ingestionMetadata?.sourceName,
            "test-source-name"
        )
        XCTAssertEqual(
            event?.ingestionMetadata?.sourceVersion,
            "test-source-version"
        )
    }

    func testFromString_withNullValues() {
        let eventString = """
            {
                "event_type": "test",
                "user_id": "test-user",
                "device_id": "test-device",
                "time": 1670030478000,
                "platform": null,
                "event_properties": {
                    "integer": 1,
                    "string": null,
                    "array": null
                }
            }
            """

        let event = try? BaseEvent.fromString(jsonString: eventString)
        XCTAssertEqual(event?.eventType, "test")
        XCTAssertEqual(event?.userId, "test-user")
        XCTAssertEqual(event?.deviceId, "test-device")
        XCTAssertEqual(event?.timestamp, 1_670_030_478_000)
        XCTAssertEqual(event?.platform, nil)
        XCTAssertEqual(
            event?.eventProperties!["integer"] as! Int,
            1
        )
        XCTAssertEqual(
            event?.eventProperties!["string"] as? String,
            nil
        )
        XCTAssertEqual(
            event?.eventProperties!["array"] as? [Double],
            nil
        )
    }

    func testMergeEventOptionsToEvent() {
        let event = BaseEvent(
            userId: "userId-event",
            deviceId: "deviceId-event",
            sessionId: 111,
            city: "city-event",
            eventType: "eventType-event"
        )

        let eventOptions = EventOptions(
            userId: "userId-options",
            sessionId: -1,
            country: "country-options",
            city: "city-options"
        )

        event.mergeEventOptions(eventOptions: eventOptions)

        XCTAssertEqual(event.userId, "userId-options")
        XCTAssertEqual(event.deviceId, "deviceId-event")
        XCTAssertEqual(event.sessionId, -1)
        XCTAssertEqual(event.country, "country-options")
        XCTAssertEqual(event.city, "city-options")
        XCTAssertEqual(event.eventType, "eventType-event")
    }

    func testMergeEventOptionsToOptions() {
        let options = EventOptions(
            userId: "userId",
            deviceId: "deviceId",
            sessionId: 111,
            city: "city"
        )

        let sourceOptions = EventOptions(
            userId: "userId-options",
            sessionId: -1,
            country: "country-options",
            city: "city-options"
        )

        options.mergeEventOptions(eventOptions: sourceOptions)

        XCTAssertEqual(options.userId, "userId-options")
        XCTAssertEqual(options.deviceId, "deviceId")
        XCTAssertEqual(options.sessionId, -1)
        XCTAssertEqual(options.country, "country-options")
        XCTAssertEqual(options.city, "city-options")
    }
}
// swiftlint:enable force_cast
