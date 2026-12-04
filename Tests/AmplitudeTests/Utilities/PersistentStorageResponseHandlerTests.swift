//
//  PersistentStorageResponseHandlerTests.swift
//
//
//  Created by Marvin Liu on 12/2/22.
//

import XCTest

@testable import AmplitudeSwift

final class PersistentStorageResponseHandlerTests: XCTestCase {
    private var configuration: Configuration!
    private var amplitude: Amplitude!
    private var storage: PersistentStorage!
    private var eventPipeline: EventPipeline!
    private var eventBlock: URL!
    private var eventsString: String!
    private let logger = ConsoleLogger()
    private let diagonostics = Diagnostics()
    private let diagnosticsClient = FakeDiagnosticsClient()

    override func setUp() {
        super.setUp()
        storage = PersistentStorage(storagePrefix: "storage", logger: self.logger, diagonostics: self.diagonostics, diagnosticsClient: self.diagnosticsClient)
        configuration = Configuration(apiKey: "testApiKey", storageProvider: storage, httpClient: RemoteConfigMockServer())
        amplitude = Amplitude(configuration: configuration)
        eventPipeline = EventPipeline(amplitude: amplitude)
        eventBlock = URL(string: "test")
    }

    func testSuccessDeletesBatchBeforeGlobalAndEventCallbacks() throws {
        let storage = PersistentStorage(storagePrefix: "callback-order-\(UUID().uuidString)", logger: nil,
                                        diagonostics: diagonostics, diagnosticsClient: diagnosticsClient)
        defer { storage.reset() }
        var batch: URL!
        var callbacks = [String]()
        let delivered = expectation(description: "callbacks delivered")
        configuration.callback = { _, _, _ in
            XCTAssertFalse(FileManager.default.fileExists(atPath: batch.path))
            callbacks.append("global")
        }
        let event = BaseEvent(eventType: "test")
        event.insertId = UUID().uuidString
        event.callback = { _, _, _ in
            XCTAssertFalse(FileManager.default.fileExists(atPath: batch.path))
            callbacks.append("event")
            delivered.fulfill()
        }
        try storage.write(key: .EVENTS, value: event)
        storage.rollover()
        let files: [URL] = try XCTUnwrap(storage.read(key: .EVENTS))
        batch = try XCTUnwrap(files.first)
        let payload = try XCTUnwrap(storage.getEventsString(eventBlock: batch))
        let handler = PersistentStorageResponseHandler(configuration: configuration, storage: storage,
            eventPipeline: eventPipeline, eventBlock: batch, eventsString: payload, diagnosticsClient: diagnosticsClient)
        let handled: Bool = handler.handle(result: .success(200))
        XCTAssertTrue(handled)
        wait(for: [delivered], timeout: 10)
        XCTAssertEqual(callbacks, ["global", "event"])
        XCTAssertNil(storage.getEventCallback(insertId: try XCTUnwrap(event.insertId)))
    }

    func testCallbackCanRegisterAnotherCallbackWithTheSameInsertId() throws {
        let storage = PersistentStorage(storagePrefix: UUID().uuidString, logger: nil,
            diagonostics: diagonostics, diagnosticsClient: diagnosticsClient)
        defer { storage.reset() }
        let delivered = expectation(description: "replacement callback registered")
        let insertId = UUID().uuidString
        let replacement = BaseEvent(eventType: "replacement")
        replacement.insertId = insertId
        replacement.callback = { _, _, _ in }
        let event = BaseEvent(eventType: "original")
        event.insertId = insertId
        event.callback = { _, _, _ in
            // This also verifies that user callbacks run outside storage synchronization.
            do {
                try storage.write(key: .EVENTS, value: replacement)
            } catch {
                XCTFail("Failed to register replacement callback: \(error)")
            }
            delivered.fulfill()
        }
        try storage.write(key: .EVENTS, value: event)
        storage.rollover()
        let files: [URL] = try XCTUnwrap(storage.read(key: .EVENTS))
        let batch = try XCTUnwrap(files.first)
        let payload = try XCTUnwrap(storage.getEventsString(eventBlock: batch))
        let handler = PersistentStorageResponseHandler(configuration: configuration, storage: storage,
            eventPipeline: eventPipeline, eventBlock: batch, eventsString: payload, diagnosticsClient: diagnosticsClient)
        let handled: Bool = handler.handle(result: .success(200))
        XCTAssertTrue(handled)
        wait(for: [delivered], timeout: 10)
        XCTAssertNotNil(storage.getEventCallback(insertId: insertId), "Do not delete a registration made during the callback")
    }

    func testDroppedEventDiagnosticsDoNotCopyEventOrServerMessage() {
        let recorded = expectation(description: "dropped event diagnostic")
        let callback = expectation(description: "original response callback")
        let diagnostics = FakeDiagnosticsClient(onRecordEvent: { name, properties in
            guard name == "analytics.events.dropped" else { return }
            XCTAssertEqual(Set(properties?.keys.map { $0 } ?? []), ["count", "code"])
            XCTAssertEqual(properties?["count"] as? Int, 1)
            XCTAssertEqual(properties?["code"] as? Int, 413)
            recorded.fulfill()
        })
        let event = BaseEvent(eventType: "private-event-name")
        let message = "private-server-response"
        configuration.callback = { returnedEvent, code, returnedMessage in
            XCTAssertEqual(returnedEvent.eventType, event.eventType)
            XCTAssertEqual(code, 413)
            XCTAssertEqual(returnedMessage, message)
            callback.fulfill()
        }
        let handler = PersistentStorageResponseHandler(configuration: configuration, storage: storage,
            eventPipeline: eventPipeline, eventBlock: eventBlock, eventsString: "[\(event.toString())]",
            diagnosticsClient: diagnostics)
        XCTAssertTrue(handler.handlePayloadTooLargeResponse(data: ["error": message]))
        wait(for: [callback, recorded], timeout: 3)
    }

    func testInit() {
        eventsString = """
            [
                {"event_type": "test"}
            ]
            """
        let handler = PersistentStorageResponseHandler(
            configuration: configuration,
            storage: storage,
            eventPipeline: eventPipeline,
            eventBlock: eventBlock,
            eventsString: eventsString,
            diagnosticsClient: self.diagnosticsClient
        )

        XCTAssertEqual(handler.eventsString, eventsString)
    }

    func testRemoveEventCallbackByEventsString_callsTakeEventCallback() {
        let eventsString = """
            [
              {"event_type":"test","insert_id":"e3e4488d-6877-4775-ae88-344df7ccd5d8","user_id":"test-user"},
              {"event_type":"test","insert_id":"c8d58999-7539-4184-8a7d-54302697baf0","user_id":"test-user"}
            ]
            """
        let fakePersistentStorage = FakePersistentStorage(storagePrefix: "storage", logger: self.logger, diagonostics: self.diagonostics, diagnosticsClient: self.diagnosticsClient)
        let handler = PersistentStorageResponseHandler(
            configuration: configuration,
            storage: fakePersistentStorage,
            eventPipeline: eventPipeline,
            eventBlock: eventBlock,
            eventsString: eventsString,
            diagnosticsClient: self.diagnosticsClient
        )

        handler.removeEventCallbackByEventsString(eventsString: eventsString)
        XCTAssertEqual(
            fakePersistentStorage.haveBeenCalledWith.count,
            2
        )
        XCTAssertEqual(
            fakePersistentStorage.haveBeenCalledWith[0],
            "takeEventCallback(insertId: e3e4488d-6877-4775-ae88-344df7ccd5d8)"
        )
        XCTAssertEqual(
            fakePersistentStorage.haveBeenCalledWith[1],
            "takeEventCallback(insertId: c8d58999-7539-4184-8a7d-54302697baf0)"
        )
    }

    func testRemoveEventCallbackByEventsString_notCallTakeEventCallback() {
        // insert_id format, missing insert_id
        let eventsString = """
            [
              {"event_type":"wrong-insert_id-format","insert_id":"6877-4775-ae88-344df7ccd5d8","user_id":"test-user"},
              {"event_type":"missing-insert_id","user_id":"test-user"}
            ]
            """

        let fakePersistentStorage = FakePersistentStorage(storagePrefix: "storage", logger: self.logger, diagonostics: self.diagonostics, diagnosticsClient: self.diagnosticsClient)
        let handler = PersistentStorageResponseHandler(
            configuration: configuration,
            storage: fakePersistentStorage,
            eventPipeline: eventPipeline,
            eventBlock: eventBlock,
            eventsString: eventsString,
            diagnosticsClient: self.diagnosticsClient
        )

        handler.removeEventCallbackByEventsString(eventsString: eventsString)
        XCTAssertEqual(
            fakePersistentStorage.haveBeenCalledWith.count,
            0
        )
    }

    func testHandleSuccessResponseWithInvalidEventsString_removesEventBlockAndEventCallback() {
        // valid event, invalid event
        let eventsString = """
            [
              {"event_type":"valid-event","insert_id":"e3e4488d-6877-4775-ae88-344df7ccd5d8","user_id":"test-user"},
              {"event_type":"invalid-event",user_id:test-user,xxx}
            ]
            """

        let fakePersistentStorage = FakePersistentStorage(storagePrefix: "storage", logger: self.logger, diagonostics: self.diagonostics, diagnosticsClient: self.diagnosticsClient)
        let handler = PersistentStorageResponseHandler(
            configuration: configuration,
            storage: fakePersistentStorage,
            eventPipeline: eventPipeline,
            eventBlock: eventBlock,
            eventsString: eventsString,
            diagnosticsClient: self.diagnosticsClient
        )

        let _: Bool = handler.handleSuccessResponse(code: 200)
        XCTAssertEqual(
            fakePersistentStorage.haveBeenCalledWith[0],
            "remove(eventBlock: \(eventBlock.absoluteURL))"
        )
        XCTAssertEqual(
            fakePersistentStorage.haveBeenCalledWith[1],
            "takeEventCallback(insertId: e3e4488d-6877-4775-ae88-344df7ccd5d8)"
        )
    }

    func testInvalidAPIKey() {
        // 2 valid events
        let eventsString = """
            [
              {"event_type":"valid-event","insert_id":"1621D025-A754-42EB-9305-307F36217C78","user_id":"test-user"},
              {"event_type":"valid-event","insert_id":"AE7550E1-C8F0-4583-81D3-0561830A09DD","user_id":"test-user"},
            ]
            """

        let fakePersistentStorage = FakePersistentStorage(storagePrefix: "storage",
                                                          logger: logger,
                                                          diagonostics: diagonostics,
                                                          diagnosticsClient: self.diagnosticsClient)
        let handler = PersistentStorageResponseHandler(
            configuration: configuration,
            storage: fakePersistentStorage,
            eventPipeline: eventPipeline,
            eventBlock: eventBlock,
            eventsString: eventsString,
            diagnosticsClient: self.diagnosticsClient
        )

        let _: Bool = handler.handleBadRequestResponse(data: ["error": "Invalid API key: \(configuration.apiKey)"])
        XCTAssertTrue(fakePersistentStorage.haveBeenCalledWith.contains("remove(eventBlock: \(eventBlock.absoluteURL))"))
    }
}
