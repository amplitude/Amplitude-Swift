//
//  HttpClientTests.swift
//
//
//  Created by Marvin Liu on 11/24/22.
//

import XCTest

@testable import AmplitudeSwift

final class HttpClientTests: XCTestCase {
    private var configuration: Configuration!
    private let diagonostics: Diagnostics = Diagnostics()

    override func setUp() {
        super.setUp()
        configuration = Configuration(apiKey: "testApiKey", httpClient: RemoteConfigMockServer())
    }

    func testCustomHandlerReceivesCompleteCompressedRequest() {
        let completed = expectation(description: "upload completed once")
        completed.assertForOverFulfill = true
        let config = Configuration(apiKey: "testApiKey", enableDiagnostics: false, httpClient: ClosureHttpClient({ request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if request.httpMethod == "POST" {
                XCTAssertEqual(request.url?.absoluteString, Constants.DEFAULT_API_HOST)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Encoding"), "gzip")
                let body = request.httpBody?.gunzipped()
                XCTAssertNotNil(body)
                XCTAssertTrue(String(data: body ?? Data(), encoding: .utf8)?.contains("testApiKey") == true)
            }
            return (Data(#"{"configs":{}}"#.utf8), response)
        }))
        let client = AnalyticsHttpClient(configuration: config, diagnostics: diagonostics, serverZone: config.serverZone)
        _ = client.upload(events: "[]") { result in
            XCTAssertEqual(try? result.get(), 200)
            completed.fulfill()
        }
        waitForExpectations(timeout: 3)
    }

    func testCustomHandlerCancellation() {
        let started = expectation(description: "custom transport started")
        let cancelled = expectation(description: "custom transport cancelled")
        let completed = expectation(description: "upload failed with cancellation")
        let config = Configuration(apiKey: "testApiKey", enableDiagnostics: false, httpClient: ClosureHttpClient({ request in
            if request.httpMethod != "POST" {
                throw URLError(.cancelled)
            }
            return try await withTaskCancellationHandler(operation: {
                started.fulfill()
                try await Task.sleep(nanoseconds: 60 * NSEC_PER_SEC)
                throw URLError(.timedOut)
            }, onCancel: { cancelled.fulfill() })
        }))
        let client = AnalyticsHttpClient(configuration: config, diagnostics: diagonostics, serverZone: config.serverZone)
        let cancel = client.upload(events: "[]") { result in
            guard case .failure(let error) = result else { return XCTFail("Expected cancellation") }
            XCTAssertEqual((error as? URLError)?.code, .cancelled)
            completed.fulfill()
        }
        wait(for: [started], timeout: 3)
        cancel?()
        cancel?()
        wait(for: [cancelled, completed], timeout: 3)
    }

    func testRequestConstructionFailureUsesCallbackQueue() {
        configuration.serverUrl = "local host"
        let logger = CapturingLogger()
        configuration.loggerProvider = logger
        let queue = DispatchQueue(label: "http-failure-test")
        let key = DispatchSpecificKey<Bool>()
        queue.setSpecific(key: key, value: true)
        let completed = expectation(description: "request construction failure on callback queue")
        let client = AnalyticsHttpClient(configuration: configuration, diagnostics: diagonostics, callbackQueue: queue, serverZone: configuration.serverZone)
        let cancellation = client.upload(events: "[]") { result in
            XCTAssertEqual(DispatchQueue.getSpecific(key: key), true)
            guard case .failure = result else { return XCTFail("Expected invalid URL failure") }
            completed.fulfill()
        }
        XCTAssertNil(cancellation)
        wait(for: [completed], timeout: 3)
        XCTAssertTrue(logger.messages.contains("Failed to construct request: Exception: invalid URL"))
        XCTAssertFalse(logger.messages.joined().contains("local host"))
    }

    func testFailedResponseDoesNotLogBodyAndPreservesErrorData() {
        let logger = CapturingLogger()
        let marker = "private-response-user@example.com"
        let completed = expectation(description: "failed response")
        let config = Configuration(apiKey: "testApiKey", logLevel: .debug, loggerProvider: logger,
                                   enableDiagnostics: false, httpClient: ClosureHttpClient({ request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
            return (Data(marker.utf8), response)
        }))
        _ = AnalyticsHttpClient(configuration: config, diagnostics: diagonostics, serverZone: config.serverZone).upload(events: "[]") { result in
            guard case .failure(let error) = result,
                  case AnalyticsHttpClient.Exception.httpError(let code, let data) = error else {
                XCTFail("Expected HTTP error")
                completed.fulfill()
                return
            }
            XCTAssertEqual(code, 400)
            XCTAssertEqual(data, Data(marker.utf8))
            completed.fulfill()
        }
        waitForExpectations(timeout: 3)
        XCTAssertTrue(logger.messages.contains { $0.contains("400") })
        XCTAssertFalse(logger.messages.joined().contains(marker))
    }

    func testTransportErrorDoesNotLogDescriptionAndPreservesOriginalError() {
        let logger = CapturingLogger()
        let marker = "https://example.com/private?token=secret"
        let failure = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut,
                              userInfo: [NSLocalizedDescriptionKey: marker])
        let completed = expectation(description: "transport failure")
        let config = Configuration(apiKey: "testApiKey", logLevel: .debug, loggerProvider: logger,
                                   enableDiagnostics: false, httpClient: ClosureHttpClient({ _ in throw failure }))
        _ = AnalyticsHttpClient(configuration: config, diagnostics: diagonostics, serverZone: config.serverZone).upload(events: "[]") { result in
            guard case .failure(let error) = result else {
                XCTFail("Expected transport failure")
                completed.fulfill()
                return
            }
            XCTAssertEqual((error as NSError).userInfo[NSLocalizedDescriptionKey] as? String, marker)
            completed.fulfill()
        }
        waitForExpectations(timeout: 3)
        XCTAssertTrue(logger.messages.contains { $0.contains(String(NSURLErrorTimedOut)) })
        XCTAssertFalse(logger.messages.joined().contains(marker))
    }

    func testGetUrlWithDefault() {
        let httpClient = AnalyticsHttpClient(configuration: configuration, diagnostics: diagonostics, serverZone: configuration.serverZone)
        XCTAssertEqual(httpClient.getUrl(), Constants.DEFAULT_API_HOST)
    }

    func testNetworkTrackingDebugLogsDoNotIncludeRequestURLs() {
        let logger = CapturingLogger()
        let config = Configuration(apiKey: "testApiKey", logLevel: .debug, loggerProvider: logger,
                                   offline: NetworkConnectivityCheckerPlugin.Disabled,
                                   enableAutoCaptureRemoteConfig: false, enableDiagnostics: false,
                                   httpClient: RemoteConfigMockServer())
        let amplitude = Amplitude(configuration: config)
        let plugin = NetworkTrackingPlugin()
        plugin.setup(amplitude: amplitude)
        plugin.compileConfig(.default)
        plugin.optOut = false
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: URL(string: "https://example.com/private-path?token=private-token")!)
        // Exercise the hooks directly without issuing a network request.
        plugin.onTaskResume(task)
        plugin.onTask(task, setState: .running)
        let messages = logger.messages.joined()
        XCTAssertTrue(messages.contains("Tracked task resumed"))
        XCTAssertTrue(messages.contains("Tracked task state"))
        XCTAssertFalse(messages.contains("example.com"))
        XCTAssertFalse(messages.contains("private-path"))
        XCTAssertFalse(messages.contains("private-token"))
    }

    func testGetUrlWithCustomUrl() {
        let customUrl = "https//localhost.test"
        configuration.serverUrl = customUrl
        let httpClient = AnalyticsHttpClient(configuration: configuration, diagnostics: diagonostics, serverZone: configuration.serverZone)
        XCTAssertEqual(httpClient.getUrl(), customUrl)
    }

    func testGetRequestWithInvalidUrl() {
        let invalidUrl = "local host"
        configuration.serverUrl = invalidUrl
        let httpClient = AnalyticsHttpClient(configuration: configuration, diagnostics: diagonostics, serverZone: configuration.serverZone)

        XCTAssertThrowsError(try httpClient.getRequest(isGzipEncoded: false)) { error in
            guard case AnalyticsHttpClient.Exception.invalidUrl(let url) = error else {
                return XCTFail("not getting invalidUrl error")
            }
            XCTAssertEqual(url, invalidUrl)
        }
    }

    func testGetRequestData() {
        let httpClient = FakeHttpClient(configuration: configuration, diagnostics: diagonostics, serverZone: configuration.serverZone)
        let event = BaseEvent(userId: "unit-test user", eventType: "unit-test event")

        let expectedRequestPayload = """
            {"api_key":"testApiKey","client_upload_time":"2023-10-24T18:16:24.000Z","events":[\(event.toString())]}
            """.data(using: .utf8)

        let (result, isGzipEncoded) = httpClient.getRequestData(events: "[\(event.toString())]")

        XCTAssertEqual(result?.gunzipped(), expectedRequestPayload)
        XCTAssertTrue(isGzipEncoded)
    }

    func testGetResponseDataWithDiagnostic() {
        let httpClient = FakeHttpClient(configuration: configuration, diagnostics: diagonostics, serverZone: configuration.serverZone)
        let event = BaseEvent(userId: "unit-test user", eventType: "unit-test event")
        diagonostics.addMalformedEvent(DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "private-event")))
        let expectedRequestPayload: Data? = """
            {"api_key":"testApiKey","client_upload_time":"2023-10-24T18:16:24.000Z","events":[\(event.toString())],"request_metadata":{"sdk":{"error_logs":["Malformed event JSON discarded: DecodingError.dataCorrupted"]}}}
            """.data(using: .utf8)
        let (result, isGzipEncoded) = httpClient.getRequestData(events: "[\(event.toString())]")

        XCTAssertEqual(result?.gunzipped(), expectedRequestPayload)
        XCTAssertTrue(isGzipEncoded)
    }

    func testUploadWithInvalidApiKey() {
        configuration = Configuration(apiKey: "testApiKey", httpClient: ClosureHttpClient { request in
            if request.httpMethod != "POST" { return try await RemoteConfigMockServer().send(request) }
            return (Data("Invalid API key: testApiKey".utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!)
        })
        let httpClient = AnalyticsHttpClient(configuration: configuration, diagnostics: diagonostics, serverZone: configuration.serverZone)
        let asyncExpectation = expectation(description: "Async function")
        let event1 = BaseEvent(userId: "unit-test user", deviceId: "unit-test device", eventType: "unit-test event")
        _ = httpClient.upload(events: "[\(event1.toString())]") { result in
            guard case .failure(let error) = result else {
                return XCTFail("not getting upload failure")
            }
            guard case AnalyticsHttpClient.Exception.httpError(let code, let data) = error else {
                return XCTFail("not getting httpError error")
            }
            XCTAssertEqual(code, 400)
            XCTAssertTrue(String(data: data!, encoding: .utf8)!.contains("Invalid API key: testApiKey"))
            asyncExpectation.fulfill()
        }
        wait(for: [asyncExpectation], timeout: 5)
    }

    // MARK: - Failed response logging

    private static let sensitiveMarker = "sensitive-marker-42"

    private func uploadAndCaptureLogs(statusCode: Int, headers: [String: String]?, body: String) -> [String] {
        let logger = CapturingLogger()
        let config = Configuration(apiKey: "testApiKey",
                                   loggerProvider: logger,
                                   enableDiagnostics: false,
                                   httpClient: ClosureHttpClient { request in
            if request.httpMethod != "POST" { return try await RemoteConfigMockServer().send(request) }
            return (Data(body.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: headers)!)
        })
        let httpClient = AnalyticsHttpClient(configuration: config, diagnostics: diagonostics, serverZone: config.serverZone)
        let uploaded = expectation(description: "upload completed")
        let event = BaseEvent(userId: "unit-test user", deviceId: "unit-test device", eventType: "unit-test event")
        _ = httpClient.upload(events: "[\(event.toString())]") { _ in uploaded.fulfill() }
        wait(for: [uploaded], timeout: 5)
        return logger.messages
    }

    func testFailedResponseLogIdentifiesInvalidApiKeyAndDropsUnlistedFields() {
        let body = """
            {"code":400,"error":"Invalid API key: testApiKey","echo":"\(Self.sensitiveMarker)"}
            """
        let messages = uploadAndCaptureLogs(statusCode: 400, headers: ["Content-Type": "application/json"], body: body)

        XCTAssertTrue(messages.contains { $0.contains("code 400") && $0.contains("error: Invalid API key") },
                      "expected invalid-key category, got: \(messages)")
        XCTAssertFalse(messages.contains { $0.contains("testApiKey") }, "API key leaked into logs: \(messages)")
        XCTAssertFalse(messages.contains { $0.contains(Self.sensitiveMarker) }, "body leaked into logs: \(messages)")
    }

    func testFailedResponseLogOmitsNonJsonBody() {
        let body = "<html>proxy echo: \(Self.sensitiveMarker)</html>"
        let messages = uploadAndCaptureLogs(statusCode: 502, headers: ["Content-Type": "text/html"], body: body)

        XCTAssertTrue(messages.contains { $0.contains("code 502 (text/html, \(body.utf8.count) bytes)") },
                      "expected status, content type and size, got: \(messages)")
        XCTAssertFalse(messages.contains { $0.contains(Self.sensitiveMarker) }, "body leaked into logs: \(messages)")
    }

    func testFailedResponseOmitsArbitraryErrorFieldNamesAndContentType() throws {
        let marker = Self.sensitiveMarker
        let body = """
            {"error":"proxy echoed \(marker)","missing_field":"\(marker)",
             "events_with_invalid_fields":{"\(marker)":[0],"price":[1],"device_id":["\(marker)"]}}
            """
        let response = try XCTUnwrap(HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: 400,
            httpVersion: nil, headerFields: ["Content-Type": "application/x-\(marker); token=\(marker)"]))
        XCTAssertEqual(AnalyticsHttpClient.describeFailedResponse(response, data: Data(body.utf8)),
                       "Response failed with code 400 (other, \(body.utf8.count) bytes): events_with_invalid_fields: price (1 events)")
    }

    func testDescribeFailedResponseSummarizesInvalidFieldsWithoutValues() {
        let body = """
            {"code":400,"error":"Request missing required field","missing_field":"api_key",
             "events_with_invalid_fields":{"time":[0,2],"device_id":[1]},
             "events_with_missing_fields":{"event_type":[3]}}
            """
        let response = HTTPURLResponse(url: URL(string: "https://api2.amplitude.com/2/httpapi")!,
                                       statusCode: 400,
                                       httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!

        let description = AnalyticsHttpClient.describeFailedResponse(response, data: Data(body.utf8))

        XCTAssertEqual(description,
                       "Response failed with code 400 (application/json, \(body.utf8.count) bytes): "
                       + "error: Request missing required field; missing_field: api_key; "
                       + "events_with_invalid_fields: device_id (1 events), time (2 events); "
                       + "events_with_missing_fields: event_type (1 events)")
    }

    func testCustomTransportURLCodeMarksOfflineAndPreservesOriginalError() {
        struct Disconnected: CustomNSError {
            static let errorDomain = NSURLErrorDomain
            let errorCode = NSURLErrorNetworkConnectionLost
            var errorUserInfo: [String: Any] { [NSLocalizedDescriptionKey: "private-transport-detail"] }
        }

        let logger = CapturingLogger()
        let config = Configuration(apiKey: "testApiKey", logLevel: .debug, loggerProvider: logger, offline: false,
                                   httpClient: ClosureHttpClient { _ in throw Disconnected() })
        let client = AnalyticsHttpClient(configuration: config, diagnostics: diagonostics, serverZone: config.serverZone)
        let completed = expectation(description: "custom transport failure")
        _ = client.upload(events: "[]") { result in
            if case .failure(let error) = result {
                XCTAssertTrue(error is Disconnected)
            } else {
                XCTFail("Expected transport failure")
            }
            completed.fulfill()
        }
        waitForExpectations(timeout: 3)
        XCTAssertEqual(config.offline, true)
        XCTAssertTrue(logger.messages.contains { $0.contains("Disconnected") })
        XCTAssertFalse(logger.messages.joined().contains("private-transport-detail"))
    }

    func testUploadWithCannotConnectToHostError() {
        let config = Configuration(apiKey: "fake", serverUrl: "http://localhost:3000", offline: false,
                                   httpClient: ClosureHttpClient { request in
            if request.httpMethod != "POST" { return try await RemoteConfigMockServer().send(request) }
            throw URLError(.cannotConnectToHost)
        })
        let httpClient = AnalyticsHttpClient(configuration: config, diagnostics: diagonostics, serverZone: config.serverZone)
        let uploadExpectation = expectation(description: "Did Call Upload")
        let event = BaseEvent(userId: "unit-test user", eventType: "unit-test event")

        _ = httpClient.upload(events: "[\(event.toString())]") { result in
            switch result {
            case .success:
                XCTFail("Expected failure")
            case .failure(let error):
                XCTAssertEqual((error as NSError).code, NSURLErrorCannotConnectToHost)
            }

            uploadExpectation.fulfill()
        }

        waitForExpectations(timeout: 15)
        XCTAssertEqual(config.offline, true)
    }

    func testGetRequestSetsGzipHeaderWhenEnabled() throws {
        let httpClient = AnalyticsHttpClient(configuration: configuration, diagnostics: diagonostics, serverZone: configuration.serverZone)
        let request = try httpClient.getRequest(isGzipEncoded: true)

        let contentEncoding = request.value(forHTTPHeaderField: "Content-Encoding")
        XCTAssertEqual(contentEncoding, "gzip")
    }

    func testShouldCompressUploads() throws {
        // Any default URL should use compression
        for serverZone in [ServerZone.US, ServerZone.EU] {
            for useBatch in [true, false] {
                for enableRequestBodyCompression in [true, false] {
                    let config = Configuration(apiKey: "aaa",
                                               useBatch: useBatch,
                                               serverZone: serverZone,
                                               enableRequestBodyCompression: enableRequestBodyCompression, httpClient: RemoteConfigMockServer())
                    let httpClient = AnalyticsHttpClient(configuration: config, diagnostics: diagonostics, serverZone: config.serverZone)
                    XCTAssertTrue(httpClient.shouldCompressUploadBody)

                    let (_, isGzipEncoded) = httpClient.getRequestData(events: "events")
                    XCTAssertTrue(isGzipEncoded)
                }
            }
        }

        // Custom URLs should only compress if specified
        let enabledConfig = Configuration(apiKey: "aaa",
                                          serverUrl: "https://www.google.com",
                                          enableRequestBodyCompression: true, httpClient: RemoteConfigMockServer())
        let enabledHttpClient = AnalyticsHttpClient(configuration: enabledConfig,
                                           diagnostics: diagonostics, serverZone: enabledConfig.serverZone)
        XCTAssertTrue(enabledHttpClient.shouldCompressUploadBody)
        let (_, enabledRequestIsGzipEncoded) = enabledHttpClient.getRequestData(events: "events")
        XCTAssertTrue(enabledRequestIsGzipEncoded)

        let disabledConfig = Configuration(apiKey: "aaa",
                                          serverUrl: "https://www.google.com",
                                          enableRequestBodyCompression: false, httpClient: RemoteConfigMockServer())
        let disabledHttpClient = AnalyticsHttpClient(configuration: disabledConfig,
                                           diagnostics: diagonostics, serverZone: disabledConfig.serverZone)
        XCTAssertFalse(disabledHttpClient.shouldCompressUploadBody)
        let (_, disabledRequestIsGzipEncoded) = disabledHttpClient.getRequestData(events: "events")
        XCTAssertFalse(disabledRequestIsGzipEncoded)
    }
}
