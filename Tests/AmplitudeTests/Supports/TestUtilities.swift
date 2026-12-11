import Combine
import Foundation
import Network
import XCTest

@testable import AmplitudeSwift
@_spi(Internal) import AmplitudeCore

class TestEnrichmentPlugin: EnrichmentPlugin {
    let trackCompletion: (() -> Bool)?

    init(trackCompletion: (() -> Bool)? = nil) {
        self.trackCompletion = trackCompletion
    }

    override func execute(event: BaseEvent) -> BaseEvent? {
        var returnEvent: BaseEvent? = event
        if let completion = trackCompletion {
            if !completion() {
                returnEvent = nil
            }
        }
        return returnEvent
    }
}

class OutputReaderPlugin: DestinationPlugin {
    var lastEvent: BaseEvent?

    override func execute(event: BaseEvent) -> BaseEvent? {
        lastEvent = event
        return event
    }
}

class EventCollectorPlugin: DestinationPlugin {
    private let lock = NSLock()
    private var _events: [BaseEvent] = []
    /// Returns true once it has fulfilled its expectation, so `execute` can drop it.
    private var onCollected: ((Int) -> Bool)?

    /// Appended on the tracking queue, read from wherever the test is -- so both go through
    /// the lock.
    var events: [BaseEvent] {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _events
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _events = newValue
        }
    }

    override func execute(event: BaseEvent) -> BaseEvent? {
        lock.lock()
        _events.append(event)
        // The callback only fulfils an expectation, so it can run under the lock. Clearing it in
        // the same critical section means a callback the test registers in the meantime can
        // never be wiped by this one's clean-up.
        if let callback = onCollected, callback(_events.count) {
            onCollected = nil
        }
        lock.unlock()
        return event
    }

    /// Fulfils `expectation` once at least `count` events have been collected: immediately if
    /// they already have, otherwise from the tracking queue as they arrive. The check and the
    /// registration happen under one lock, so an event landing in between cannot be missed.
    /// Lets a test wait on "N events arrived" instead of sleeping and hoping.
    func fulfill(_ expectation: XCTestExpectation, whenCollected count: Int) {
        lock.lock()
        if _events.count >= count {
            lock.unlock()
            expectation.fulfill()
            return
        }
        onCollected = { collected in
            guard collected >= count else {
                return false
            }
            expectation.fulfill()
            return true
        }
        lock.unlock()
    }
}

extension Array {
    /// nil instead of a trap when `index` is out of range -- for assertions on arrays whose
    /// length is itself under test, so a wrong length fails the test rather than the bundle.
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

class FakeInMemoryStorage: Storage {
    typealias EventBlock = URL

    var keyValueStore = [String: Any?]()
    var eventsStore = [URL: [BaseEvent]]()
    var index = URL(string: "0")!
    let storageQueue = DispatchQueue(label: "Amplitude.FakeInMemoryStorage")

    private(set) var migrationCalls = 0

    func migrateIfNeeded() {
        migrationCalls += 1
    }

    func write(key: StorageKey, value: Any?) throws {
        storageQueue.sync {
            switch key {
            case .EVENTS:
                if let event = value as? BaseEvent {
                    var chunk = eventsStore[index, default: [BaseEvent]()]
                    chunk.append(event)
                    eventsStore[index] = chunk
                }
            default:
                keyValueStore[key.rawValue] = value
            }
        }
    }

    func read<T>(key: StorageKey) -> T? {
        storageQueue.sync {
            var result: T?
            switch key {
            case .EVENTS:
                result = Array(eventsStore.keys) as? T
            default:
                result = keyValueStore[key.rawValue] as? T
            }
            return result
        }
    }

    func getEventsString(eventBlock: EventBlock) -> String? {
        storageQueue.sync {
            var content: String?
            content = "["
            content = content! + (eventsStore[eventBlock] ?? []).map { $0.toString() }.joined(separator: ", ")
            content = content! + "]"
            return content
        }
    }

    func rollover() {
    }

    func reset() {
        storageQueue.sync {
            keyValueStore.removeAll()
            eventsStore.removeAll()
        }
    }

    func remove(eventBlock: EventBlock) {
        storageQueue.sync {
            _ = eventsStore.removeValue(forKey: eventBlock)
        }
    }

    func splitBlock(eventBlock: EventBlock, events: [BaseEvent]) {
    }

    func events() -> [BaseEvent] {
        storageQueue.sync {
            var result: [BaseEvent] = []
            for (_, value) in eventsStore {
                for event in value {
                    result.append(event)
                }
            }
            return result
        }
    }

    nonisolated func getResponseHandler(
        configuration: Configuration,
        eventPipeline: EventPipeline,
        eventBlock: EventBlock,
        eventsString: String
    ) -> ResponseHandler {
        FakeResponseHandler(
            configuration: configuration, storage: self, eventPipeline: eventPipeline, eventBlock: eventBlock,
            eventsString: eventsString)
    }
}

class FakeHttpClient: AnalyticsHttpClient {
    var uploadCount: Int = 0
    var uploadedEvents: [String] = []
    var uploadExpectations: [XCTestExpectation] = []
    var uploadResults: [Result<Int, Error>] = []

    let completionQueue = DispatchQueue(label: "FakeHttpClient.completionQueue")

    override func upload(events: String, completion: @escaping (_ result: Result<Int, Error>) -> Void)
        -> (@Sendable () -> Void)?
    {
        uploadCount += 1
        uploadedEvents.append(events)

        let result: Result<Int, Error>
        if uploadResults.isEmpty {
            result = .success(200)
        } else {
            result = uploadResults.removeFirst()
        }

        completionQueue.async { [weak self] in
            completion(result)

            if let self, !self.uploadExpectations.isEmpty {
                self.uploadExpectations.removeFirst().fulfill()
            }
        }
        return {}
    }

    override func getDate() -> Date {
        // timestamp of 2023-10-24T18:16:24.000 in UTC time zone
        return Date(timeIntervalSince1970: 1_698_171_384)
    }
}

class FakeResponseHandler: ResponseHandler {
    let configuration: Configuration
    let storage: FakeInMemoryStorage
    let eventPipeline: EventPipeline
    let eventBlock: URL
    let eventsString: String

    init(
        configuration: Configuration,
        storage: FakeInMemoryStorage,
        eventPipeline: EventPipeline,
        eventBlock: URL,
        eventsString: String
    ) {
        self.configuration = configuration
        self.storage = storage
        self.eventPipeline = eventPipeline
        self.eventBlock = eventBlock
        self.eventsString = eventsString
    }

    func handle(result: Result<Int, Error>) -> Bool {
        switch result {
        case .success(let code):
            return handleSuccessResponse(code: code)
        default:
            return false
        }
    }

    func handleSuccessResponse(code: Int) -> Bool {
        storage.remove(eventBlock: eventBlock)
        return true
    }

    func handle(result: Result<Int, any Error>) {
        let _: Bool = handle(result: result)
    }

    func handleSuccessResponse(code: Int) {
        let _: Bool = handleSuccessResponse(code: code)
    }

    func handleBadRequestResponse(data: [String: Any]) {
    }

    func handlePayloadTooLargeResponse(data: [String: Any]) {
    }

    func handleTooManyRequestsResponse(data: [String: Any]) {
    }

    func handleTimeoutResponse(data: [String: Any]) {
    }

    func handleFailedResponse(data: [String: Any]) {
    }
}

class FakePersistentStorage: PersistentStorage {
    // Array to store the method invocation history for testing verification purpose
    var haveBeenCalledWith = [String]()

    override func takeEventCallback(insertId: String) -> EventCallback? {
        haveBeenCalledWith.append("takeEventCallback(insertId: \(insertId))")
        return nil
    }

    override func remove(eventBlock: EventBlock) {
        haveBeenCalledWith.append("remove(eventBlock: \(eventBlock.absoluteURL))")
    }

    override func write(key: StorageKey, value: Any?) throws {
        haveBeenCalledWith.append("write(key: \(key.rawValue), \(String(describing: value!)))")
    }

    override func read<T>(key: StorageKey) -> T? {
        haveBeenCalledWith.append("read(key: \(key.rawValue))")
        return nil
    }
}

class TestPersistentStorage: PersistentStorage {
    func events() -> [BaseEvent] {
        var result: [BaseEvent] = []

        let eventFiles: [URL]? = read(key: StorageKey.EVENTS)
        if let eventFiles {
            for eventFile in eventFiles {
                guard let eventsString = getEventsString(eventBlock: eventFile) else {
                    continue
                }
                if eventsString.isEmpty {
                    continue
                }

                if let events = BaseEvent.fromArrayString(jsonString: eventsString) {
                    for event in events {
                        result.append(event)
                    }
                }
            }
        }

        return result
    }
}

class TestIdentifyInterceptor: IdentifyInterceptor {
    private var overridenIdentifyBatchIntervalMillis: Int?

    override func getIdentifyBatchInterval() -> TimeInterval {
        if let overridenIdentifyBatchIntervalMillis {
            return TimeInterval.milliseconds(overridenIdentifyBatchIntervalMillis)
        }
        return super.getIdentifyBatchInterval()
    }

    public func setIdentifyBatchInterval(_ identifyBatchIntervalMillis: Int) {
        overridenIdentifyBatchIntervalMillis = identifyBatchIntervalMillis
    }
}

class FakeSandboxHelperWithAppSandboxContainer: SandboxHelper {
    override func getEnvironment() -> [String: String] {
        return ["APP_SANDBOX_CONTAINER_ID": "test-container-id"]
    }
}

class FakePersistentStorageAppSandboxEnabled: PersistentStorage {
    override internal func isStorageSandboxed() -> Bool {
        return true
    }
}

class FakeAmplitudeWithNoInstNameOnlyMigration: Amplitude {
    override func migrateInstanceOnlyStorages() {
        // do nothing
    }
}

class FakeAmplitudeWithSandboxEnabled: Amplitude {
    override internal func isSandboxEnabled() -> Bool {
        return true
    }
}

final class MockPathCreation: PathCreationProtocol {
    var networkPathPublisher: AnyPublisher<NetworkPath, Never>?
    private let subject = PassthroughSubject<NetworkPath, Never>()

    func start(queue: DispatchQueue) {
        networkPathPublisher = subject.eraseToAnyPublisher()
    }

    // Method to simulate network change in tests
    func simulateNetworkChange(status: NWPath.Status) {
        let networkPath = NetworkPath(status: status)
        subject.send(networkPath)
    }
}

class SessionsWithDelayedEventStartProcessing: Sessions {
    override func processEvent(event: BaseEvent, inForeground: Bool) -> [BaseEvent] {
        if event.eventType == Constants.AMP_SESSION_START_EVENT {
            sleep(3)
        }
        return super.processEvent(event: event, inForeground: inForeground)
    }
}

actor FakeDiagnosticsClient: CoreDiagnostics {

    let didLastRunCrash = false

    private let onIncrement: (@Sendable (String) -> Void)?
    private let onRecordEvent: (@Sendable (String, [String: any Sendable]?) -> Void)?

    init(onIncrement: (@Sendable (String) -> Void)? = nil,
         onRecordEvent: (@Sendable (String, [String: any Sendable]?) -> Void)? = nil) {
        self.onIncrement = onIncrement
        self.onRecordEvent = onRecordEvent
    }

    func setTag(name: String, value: String) { }

    func setTags(_ tags: [String: String]) { }

    func getTag(name: String) async -> String? {
        return nil
    }

    func getTags() async -> [String: String] {
        return [:]
    }

    func increment(name: String) { onIncrement?(name) }

    func increment(name: String, size: Int) { onIncrement?(name) }

    func recordHistogram(name: String, value: Double) { }

    func recordEvent(name: String, properties: [String: any Sendable]?) { onRecordEvent?(name, properties) }

    func flush() async {}
}

struct ClosureHttpClient: HttpClient {
    let handler: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    init(_ handler: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        await Task.yield()
        return try await handler(request)
    }
}

// Capture messages before OSLog privacy handling, including custom logger consumers.
final class CapturingLogger: Logger, @unchecked Sendable {
    typealias LogLevel = LogLevelEnum
    var logLevel = LogLevelEnum.debug.rawValue
    private let lock = NSLock()
    private var captured: [String] = []

    var messages: [String] {
        lock.lock()
        defer { lock.unlock() }
        return captured
    }

    private func capture(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        captured.append(message)
    }

    func error(message: String) { capture(message) }
    func warn(message: String) { capture(message) }
    func log(message: String) { capture(message) }
    func debug(message: String) { capture(message) }
}

// Identify holds a concrete ConsoleLogger, so its warnings are captured through a subclass.
final class CapturingConsoleLogger: ConsoleLogger, @unchecked Sendable {
    private let capturing = CapturingLogger()

    var messages: [String] { capturing.messages }

    override func error(message: String) { capturing.error(message: message) }
    override func warn(message: String) { capturing.warn(message: message) }
    override func log(message: String) { capturing.log(message: message) }
    override func debug(message: String) { capturing.debug(message: message) }
}

extension BaseEvent {
    func toString(file: StaticString = #filePath, line: UInt = #line) -> String {
        do {
            return try encodedJSONString()
        } catch {
            XCTFail("Could not encode event fixture: \(error)", file: file, line: line)
            return ""
        }
    }
}
