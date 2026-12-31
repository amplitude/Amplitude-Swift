import XCTest

#if os(iOS) || os(tvOS) || targetEnvironment(macCatalyst)
@testable import AmplitudeSwift

final class AmplitudeIOSTests: XCTestCase {
    private final class VersionStorage: FakeInMemoryStorage {
        override func read<T>(key: StorageKey) -> T? {
            assertVersionAccess(key)
            return super.read(key: key)
        }

        override func write(key: StorageKey, value: Any?) throws {
            assertVersionAccess(key)
            try super.write(key: key, value: value)
        }

        var allowsMainThreadVersionAccess = true

        private func assertVersionAccess(_ key: StorageKey) {
            if Thread.isMainThread && (key == .APP_BUILD || key == .APP_VERSION) {
                XCTAssertTrue(allowsMainThreadVersionAccess, "Lifecycle callback accessed version storage on main")
            }
        }
    }

    private var storageMem: FakeInMemoryStorage!
    private var interceptStorageMem: FakeInMemoryStorage!
    private var window: UIWindow!
    private var rootViewController: UIViewController!

    override func setUp() {
        super.setUp()
        storageMem = FakeInMemoryStorage()
        interceptStorageMem = FakeInMemoryStorage()

        window = UIWindow()
        rootViewController = UIViewController()
        window.addSubview(rootViewController.view)
    }

    override func tearDown() {
        IOSVendorSystem.overrideApplicationState(nil)
        super.tearDown()
    }

    func testForegroundEventsStayAheadOfCallerEventsAndBackgrounding() throws {
        try assertLifecycleOrdering(notification: UIApplication.willEnterForegroundNotification, instanceName: #function)
    }

    func testActiveFallbackEventsStayAheadOfCallerEventsAndBackgrounding() throws {
        try assertLifecycleOrdering(notification: UIApplication.didBecomeActiveNotification, instanceName: #function)
    }

    func testColdLaunchEventsStayAheadOfCallerEventsAndBackgrounding() throws {
        try assertLifecycleOrdering(notification: UIApplication.didBecomeActiveNotification, instanceName: #function,
                                    initialState: .inactive, receivesLaunch: true)
    }

    private func assertLifecycleOrdering(notification: Notification.Name, instanceName: String,
                                         initialState: UIApplication.State = .background, receivesLaunch: Bool = false) throws {
        IOSVendorSystem.overrideApplicationState(initialState)
        let versionStorage = VersionStorage()
        try versionStorage.write(key: StorageKey.APP_BUILD, value: "old-build")
        try versionStorage.write(key: StorageKey.APP_VERSION, value: "old-version")
        let amplitude = Amplitude(configuration: Configuration(
            apiKey: "local-test", instanceName: instanceName,
            storageProvider: versionStorage, identifyStorageProvider: interceptStorageMem,
            autocapture: [.sessions, .appLifecycles],
            offline: NetworkConnectivityCheckerPlugin.Disabled,
            enableAutoCaptureRemoteConfig: false,
            httpClient: RemoteConfigMockServer()
        ))
        let collector = EventCollectorPlugin()
        amplitude.add(plugin: collector)
        amplitude.waitForTrackingQueue()

        versionStorage.allowsMainThreadVersionAccess = false
        let releaseQueue = DispatchSemaphore(value: 0)
        amplitude.trackingQueue.async { releaseQueue.wait() }
        IOSVendorSystem.overrideApplicationState(.inactive)
        if receivesLaunch {
            NotificationCenter.default.post(name: UIApplication.didFinishLaunchingNotification, object: nil)
        }
        NotificationCenter.default.post(name: notification, object: nil)
        amplitude.track(eventType: "caller_event")
        IOSVendorSystem.overrideApplicationState(.background)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        releaseQueue.signal()
        for _ in 0..<4 { amplitude.waitForTrackingQueue() }

        versionStorage.allowsMainThreadVersionAccess = true
        XCTAssertEqual(versionStorage.read(key: .APP_BUILD) as String?, Bundle.main.infoDictionary?["CFBundleVersion"] as? String)
        XCTAssertEqual(collector.events.map { $0.eventType }, [
            Constants.AMP_SESSION_START_EVENT, Constants.AMP_APPLICATION_UPDATED_EVENT,
            Constants.AMP_APPLICATION_OPENED_EVENT, "caller_event", Constants.AMP_APPLICATION_BACKGROUNDED_EVENT
        ])
    }

    func testSDK727BackgroundLaunchDefersUntilForeground() throws {
        try assertBackgroundLifecycle(instanceName: #function, receivesLaunch: true)
    }

    func testSDK727LateBackgroundInitializationDefersUntilForeground() throws {
        try assertBackgroundLifecycle(instanceName: #function, receivesLaunch: false)
    }

    func testLateBackgroundInitializationOpensWhenForegroundNotificationWasMissed() throws {
        try assertBackgroundLifecycle(instanceName: #function, receivesLaunch: false, missesForeground: true)
    }

    func testSDK727BackgroundInstallDefersUntilForeground() throws {
        try assertBackgroundLifecycle(instanceName: #function, receivesLaunch: true, installed: true)
    }

    private func assertBackgroundLifecycle(instanceName: String, receivesLaunch: Bool,
                                           installed: Bool = false, missesForeground: Bool = false) throws {
        let lifecycleEvent = installed ? Constants.AMP_APPLICATION_INSTALLED_EVENT : Constants.AMP_APPLICATION_UPDATED_EVENT
        IOSVendorSystem.overrideApplicationState(.background)
        if !installed {
            try storageMem.write(key: StorageKey.APP_BUILD, value: "old-build")
            try storageMem.write(key: StorageKey.APP_VERSION, value: "old-version")
        }
        try storageMem.write(key: StorageKey.PREVIOUS_SESSION_ID, value: Int64(1000))
        try storageMem.write(key: StorageKey.LAST_EVENT_TIME, value: Int64(1100))
        let amplitude = Amplitude(configuration: Configuration(
            apiKey: "local-test", instanceName: instanceName,
            storageProvider: storageMem, identifyStorageProvider: interceptStorageMem,
            minTimeBetweenSessionsMillis: 300000,
            autocapture: [.sessions, .appLifecycles],
            offline: NetworkConnectivityCheckerPlugin.Disabled,
            enableAutoCaptureRemoteConfig: false,
            httpClient: RemoteConfigMockServer()
        ))
        let eventCollector = EventCollectorPlugin()
        amplitude.add(plugin: eventCollector)
        amplitude.waitForTrackingQueue()
        if receivesLaunch {
            NotificationCenter.default.post(name: UIApplication.didFinishLaunchingNotification, object: nil)
        }
        amplitude.track(event: BaseEvent(sessionId: -1, eventType: "background_work"))
        amplitude.waitForTrackingQueue()
        amplitude.waitForTrackingQueue()
        XCTAssertEqual(storageMem.events().map { $0.eventType }, ["background_work"])
        XCTAssertEqual(amplitude.getSessionId(), 1000)
        XCTAssertEqual(storageMem.read(key: StorageKey.APP_BUILD) as String?, installed ? nil : "old-build")
        // UIKit posts this with or without scenes when an app launched in the background is opened.
        if !missesForeground {
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        }
        IOSVendorSystem.overrideApplicationState(.active)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        for _ in 0..<4 { amplitude.waitForTrackingQueue() }
        let events = storageMem.events()
        XCTAssertEqual(events.map { $0.eventType }, ["background_work", Constants.AMP_SESSION_END_EVENT,
            Constants.AMP_SESSION_START_EVENT, lifecycleEvent, Constants.AMP_APPLICATION_OPENED_EVENT])
        // Activation alone does not tell where the app came from.
        XCTAssertEqual(getDictionary(try XCTUnwrap(events.last?.eventProperties))[
            Constants.AMP_APP_FROM_BACKGROUND_PROPERTY
        ] as? Bool, !missesForeground)
        XCTAssertNotEqual(amplitude.getSessionId(), 1000)
        XCTAssertTrue(events.dropFirst(2).allSatisfy { $0.sessionId == amplitude.getSessionId() })
        XCTAssertEqual(storageMem.read(key: StorageKey.APP_BUILD) as String?, Bundle.main.infoDictionary?["CFBundleVersion"] as? String)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        for _ in 0..<4 { amplitude.waitForTrackingQueue() }
        XCTAssertEqual(eventCollector.events.filter { $0.eventType == lifecycleEvent }.count, 1)
    }

    func testDidFinishLaunching_ApplicationInstalled() throws {
        IOSVendorSystem.overrideApplicationState(.inactive)
        let configuration = Configuration(
            apiKey: "api-key",
            instanceName: #function,
            storageProvider: storageMem,
            identifyStorageProvider: interceptStorageMem,
            autocapture: .appLifecycles,
            enableAutoCaptureRemoteConfig: false,
            httpClient: RemoteConfigMockServer()
        )
        let amplitude = Amplitude(configuration: configuration)
        NotificationCenter.default.post(name: UIApplication.didFinishLaunchingNotification, object: nil)
        XCTAssertTrue(storageMem.events().isEmpty)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)

        amplitude.waitForTrackingQueue()
        // wait twice for async event generate
        amplitude.waitForTrackingQueue()

        let info = Bundle.main.infoDictionary
        let currentBuild = info?["CFBundleVersion"] ?? ""
        let currentVersion = info?["CFBundleShortVersionString"] ?? ""

        let events = storageMem.events()
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0].eventType, Constants.AMP_APPLICATION_INSTALLED_EVENT)
        XCTAssertEqual(getDictionary(events[0].eventProperties!), [
            Constants.AMP_APP_BUILD_PROPERTY: currentBuild,
            Constants.AMP_APP_VERSION_PROPERTY: currentVersion
        ])
    }

    func testDidFinishLaunching_ApplicationUpdated() throws {
        IOSVendorSystem.overrideApplicationState(.inactive)
        let configuration = Configuration(
            apiKey: "api-key",
            instanceName: #function,
            storageProvider: storageMem,
            identifyStorageProvider: interceptStorageMem,
            autocapture: .appLifecycles,
            enableAutoCaptureRemoteConfig: false,
            httpClient: RemoteConfigMockServer()
        )
        try storageMem.write(key: StorageKey.APP_BUILD, value: "abc")
        try storageMem.write(key: StorageKey.APP_VERSION, value: "xyz")
        let amplitude = Amplitude(configuration: configuration)
        NotificationCenter.default.post(name: UIApplication.didFinishLaunchingNotification, object: nil)
        XCTAssertTrue(storageMem.events().isEmpty)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        amplitude.waitForTrackingQueue()
        // wait twice for async event generate
        amplitude.waitForTrackingQueue()

        let info = Bundle.main.infoDictionary
        let currentBuild = info?["CFBundleVersion"] ?? ""
        let currentVersion = info?["CFBundleShortVersionString"] ?? ""

        let events = storageMem.events()
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0].eventType, Constants.AMP_APPLICATION_UPDATED_EVENT)
        XCTAssertEqual(getDictionary(events[0].eventProperties!), [
            Constants.AMP_APP_BUILD_PROPERTY: currentBuild,
            Constants.AMP_APP_VERSION_PROPERTY: currentVersion,
            Constants.AMP_APP_PREVIOUS_BUILD_PROPERTY: "abc",
            Constants.AMP_APP_PREVIOUS_VERSION_PROPERTY: "xyz"
        ])
    }

    func testLaunchUpdateUsesIdentityWhenTrackingRuns() throws {
        let update = try XCTUnwrap(try launchUpdate(instanceName: #function) { amplitude in
            amplitude.setUserId(userId: "after launch")
        })
        XCTAssertEqual(update.userId, "after launch")
    }

    func testLaunchUpdateRespectsOptOutWhenTrackingRuns() throws {
        XCTAssertNil(try launchUpdate(instanceName: #function) { amplitude in
            amplitude.configuration.optOut = true
        })
    }

    func testLaunchUpdateRespectsAutocaptureWhenTrackingRuns() throws {
        XCTAssertNil(try launchUpdate(instanceName: #function) { amplitude in
            amplitude.autocaptureManager.handleRemoteConfig(["appLifecycles": false])
        })
    }

    private func launchUpdate(instanceName: String, configure: (Amplitude) -> Void) throws -> BaseEvent? {
        IOSVendorSystem.overrideApplicationState(.inactive)
        try storageMem.write(key: .APP_BUILD, value: "old-build")
        try storageMem.write(key: .APP_VERSION, value: "old-version")
        let configuration = lifecycleConfiguration()
        configuration.instanceName = instanceName
        let amplitude = Amplitude(configuration: configuration)
        amplitude.setUserId(userId: "before launch")
        amplitude.waitForTrackingQueue()

        amplitude.trackingQueue.suspend()
        NotificationCenter.default.post(name: UIApplication.didFinishLaunchingNotification, object: nil)
        configure(amplitude)
        IOSVendorSystem.overrideApplicationState(.active)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        amplitude.trackingQueue.resume()
        amplitude.waitForTrackingQueue()
        amplitude.waitForTrackingQueue()

        XCTAssertEqual(storageMem.read(key: .APP_BUILD) as String?, Bundle.main.infoDictionary?["CFBundleVersion"] as? String)
        return storageMem.events().first { $0.eventType == Constants.AMP_APPLICATION_UPDATED_EVENT }
    }

    func testDidFinishLaunching_ApplicationOpened() throws {
        IOSVendorSystem.overrideApplicationState(.inactive)
        let configuration = Configuration(
            apiKey: "api-key",
            storageProvider: storageMem,
            identifyStorageProvider: interceptStorageMem,
            autocapture: .appLifecycles,
            enableAutoCaptureRemoteConfig: false,
            httpClient: RemoteConfigMockServer()
        )

        let info = Bundle.main.infoDictionary
        let currentBuild = info?["CFBundleVersion"] ?? ""
        let currentVersion = info?["CFBundleShortVersionString"] ?? ""

        try storageMem.write(key: StorageKey.LAST_EVENT_TIME, value: 123 as Int64)
        try storageMem.write(key: StorageKey.APP_BUILD, value: currentBuild)
        try storageMem.write(key: StorageKey.APP_VERSION, value: currentVersion)
        let amplitude = Amplitude(configuration: configuration)
        NotificationCenter.default.post(name: UIApplication.didFinishLaunchingNotification, object: nil)
        amplitude.waitForTrackingQueue()
        // wait twice for async event generate
        amplitude.waitForTrackingQueue()

        let events = storageMem.events()
        XCTAssertEqual(events.count, 0)
    }

    func testWillEnterForegroundFromBackground() throws {
        let configuration = Configuration(
            apiKey: "api-key",
            storageProvider: storageMem,
            identifyStorageProvider: interceptStorageMem,
            autocapture: .appLifecycles,
            enableAutoCaptureRemoteConfig: false,
            httpClient: RemoteConfigMockServer()
        )

        let info = Bundle.main.infoDictionary
        let currentBuild = info?["CFBundleVersion"] ?? ""
        let currentVersion = info?["CFBundleShortVersionString"] ?? ""

        IOSVendorSystem.overrideApplicationState(.background)
        try storageMem.write(key: .APP_BUILD, value: currentBuild)
        try storageMem.write(key: .APP_VERSION, value: currentVersion)
        let amplitude = Amplitude(configuration: configuration)

        IOSVendorSystem.overrideApplicationState(.inactive)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)

        IOSVendorSystem.overrideApplicationState(.background)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)

        amplitude.waitForTrackingQueue()
        // wait twice for async event generate
        amplitude.waitForTrackingQueue()

        let events = storageMem.events()
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0].eventType, Constants.AMP_APPLICATION_OPENED_EVENT)
        XCTAssertEqual(getDictionary(events[0].eventProperties!), [
            Constants.AMP_APP_BUILD_PROPERTY: currentBuild,
            Constants.AMP_APP_VERSION_PROPERTY: currentVersion,
            Constants.AMP_APP_FROM_BACKGROUND_PROPERTY: false
        ])

        XCTAssertEqual(events[1].eventType, Constants.AMP_APPLICATION_OPENED_EVENT)
        XCTAssertEqual(getDictionary(events[1].eventProperties!), [
            Constants.AMP_APP_BUILD_PROPERTY: currentBuild,
            Constants.AMP_APP_VERSION_PROPERTY: currentVersion,
            Constants.AMP_APP_FROM_BACKGROUND_PROPERTY: true
        ])
    }

    func testDidBecomeActivePreSceneDelegate() {
        IOSVendorSystem.overrideApplicationState(.inactive)

        let configuration = Configuration(
            apiKey: "api-key",
            instanceName: #function,
            storageProvider: storageMem,
            identifyStorageProvider: interceptStorageMem,
            autocapture: .appLifecycles,
            enableAutoCaptureRemoteConfig: false,
            httpClient: RemoteConfigMockServer()
        )

        let info = Bundle.main.infoDictionary
        let currentBuild = info?["CFBundleVersion"] ?? ""
        let currentVersion = info?["CFBundleShortVersionString"] ?? ""

        let amplitude = Amplitude(configuration: configuration)

        NotificationCenter.default.post(name: UIApplication.didFinishLaunchingNotification, object: nil)

        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)

        amplitude.waitForTrackingQueue()
        // wait twice for async event generate
        amplitude.waitForTrackingQueue()

        let events = storageMem.events()
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[1].eventType, Constants.AMP_APPLICATION_OPENED_EVENT)
        XCTAssertEqual(getDictionary(events[1].eventProperties!), [
            Constants.AMP_APP_BUILD_PROPERTY: currentBuild,
            Constants.AMP_APP_VERSION_PROPERTY: currentVersion,
            Constants.AMP_APP_FROM_BACKGROUND_PROPERTY: false
        ])
    }

    func testInitialActivationResumesTimerWithoutWaitingForTracking() {
        IOSVendorSystem.overrideApplicationState(.inactive)
        let configuration = Configuration(
            apiKey: "test", flushIntervalMillis: 3_600_000, instanceName: UUID().uuidString,
            storageProvider: storageMem, identifyStorageProvider: interceptStorageMem,
            autocapture: [.appLifecycles, .sessions],
            offline: NetworkConnectivityCheckerPlugin.Disabled,
            enableAutoCaptureRemoteConfig: false, httpClient: RemoteConfigMockServer()
        )
        let amplitude = Amplitude(configuration: configuration)
        let pipeline = amplitude.plugins(type: AmplitudeDestinationPlugin.self)[0].pipeline!
        let uploadQueue = pipeline.httpClient.callbackQueue
        amplitude.waitForTrackingQueue()
        pipeline.stop()
        uploadQueue.sync {}

        amplitude.trackingQueue.suspend()
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        uploadQueue.sync {}
        XCTAssertEqual(pipeline.flushTimer?.isRunning, true)
        XCTAssertTrue(storageMem.events().isEmpty)
        amplitude.trackingQueue.resume()

        amplitude.waitForTrackingQueue()
        amplitude.waitForTrackingQueue()
        let eventTypes = storageMem.events().map(\.eventType)
        XCTAssertEqual(eventTypes, [Constants.AMP_SESSION_START_EVENT,
                                    Constants.AMP_APPLICATION_INSTALLED_EVENT,
                                    Constants.AMP_APPLICATION_OPENED_EVENT])
    }

    func testDidEnterBackground() throws {
        let configuration = Configuration(
            apiKey: "api-key",
            storageProvider: storageMem,
            identifyStorageProvider: interceptStorageMem,
            flushEventsOnClose: false,
            autocapture: .appLifecycles,
            enableAutoCaptureRemoteConfig: false,
            httpClient: RemoteConfigMockServer()
        )

        let amplitude = Amplitude(configuration: configuration)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        amplitude.waitForTrackingQueue()
        // Lifecycle consumers enqueue event processing on the same queue.
        amplitude.waitForTrackingQueue()

        let events = storageMem.events()
        XCTAssertEqual(events.count, 1)
        let event = try XCTUnwrap(events.first)
        XCTAssertEqual(event.eventType, Constants.AMP_APPLICATION_BACKGROUNDED_EVENT)
        XCTAssertNil(event.eventProperties)
    }

    func testSetupWhileAppInactive() {
        let configuration = Configuration(
            apiKey: "api-key",
            instanceName: #function,
            storageProvider: storageMem,
            identifyStorageProvider: interceptStorageMem,
            autocapture: .appLifecycles,
            enableAutoCaptureRemoteConfig: false,
            httpClient: RemoteConfigMockServer()
        )

        let info = Bundle.main.infoDictionary
        let currentBuild = info?["CFBundleVersion"] ?? ""
        let currentVersion = info?["CFBundleShortVersionString"] ?? ""

        IOSVendorSystem.overrideApplicationState(.inactive)
        let amplitude = Amplitude(configuration: configuration)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)

        amplitude.waitForTrackingQueue()
        // wait twice for async event generate
        amplitude.waitForTrackingQueue()

        let events = storageMem.events()
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[1].eventType, Constants.AMP_APPLICATION_OPENED_EVENT)
        XCTAssertEqual(getDictionary(events[1].eventProperties!), [
            Constants.AMP_APP_BUILD_PROPERTY: currentBuild,
            Constants.AMP_APP_VERSION_PROPERTY: currentVersion,
            Constants.AMP_APP_FROM_BACKGROUND_PROPERTY: false
        ])
    }

    private final class LifecycleObserver: ApplicationLifecycleObserver {
        var events: [String] = []
        var fromBackground: Bool?

        func applicationDidEnterForeground(_ transition: ForegroundTransition) {
            events.append(transition.viaActivation ? "activation" : "foreground")
            fromBackground = transition.fromBackground
        }

        func applicationDidEnterBackground(timestamp: Int64) {
            events.append("background")
        }
    }

    func testLifecycleSourceWorksWithoutAmplitude() {
        IOSVendorSystem.overrideApplicationState(.background)
        let lifecycle = VendorSystem.current.makeApplicationLifecycle()
        let observer = LifecycleObserver()
        lifecycle.addObserver(observer)
        lifecycle.addObserver(observer)
        lifecycle.start()
        lifecycle.start() // Repeated plugin setup must not duplicate platform notification delivery.
        XCTAssertTrue(observer.events.isEmpty, "A background launch should not synthesize a transition")

        NotificationCenter.default.post(name: UIApplication.didFinishLaunchingNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)

        XCTAssertEqual(observer.events, ["foreground", "background"])
        XCTAssertEqual(observer.fromBackground, true)
    }

    func testColdLaunchWithoutScenesReportsActivationInsteadOfForeground() {
        IOSVendorSystem.overrideApplicationState(.inactive)
        let lifecycle = VendorSystem.current.makeApplicationLifecycle()
        let observer = LifecycleObserver()
        lifecycle.addObserver(observer)
        lifecycle.start()

        NotificationCenter.default.post(name: UIApplication.didFinishLaunchingNotification, object: nil)
        IOSVendorSystem.overrideApplicationState(.active)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)

        XCTAssertEqual(observer.events, ["activation"])
    }

    func testLateBackgroundInitializationReportsLaunchOnceWithoutLaunchNotification() {
        IOSVendorSystem.overrideApplicationState(.background)
        let lifecycle = VendorSystem.current.makeApplicationLifecycle()
        let observer = LifecycleObserver()
        lifecycle.addObserver(observer)
        lifecycle.start()

        IOSVendorSystem.overrideApplicationState(.active)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)

        XCTAssertEqual(observer.events, ["activation"])
    }

    func testRepeatedStartWhileActiveDeliversInitialActivationOnce() {
        IOSVendorSystem.overrideApplicationState(.active)
        let lifecycle = VendorSystem.current.makeApplicationLifecycle()
        let observer = LifecycleObserver()
        lifecycle.addObserver(observer)

        XCTAssertTrue(lifecycle.start())
        XCTAssertFalse(lifecycle.start())
        lifecycle.reportCurrentState()
        lifecycle.reportCurrentState()

        XCTAssertEqual(observer.events, ["activation"])
    }

    func testLifecycleDoesNotRetainObservers() {
        let lifecycle = ApplicationLifecycle()
        weak var observer: LifecycleObserver?
        autoreleasepool {
            let temporaryObserver = LifecycleObserver()
            observer = temporaryObserver
            lifecycle.addObserver(temporaryObserver)
        }
        XCTAssertNil(observer)
        lifecycle.enterForeground()
    }

    func testForegroundPrecedesTrackingWhileQueueIsBlocked() throws {
        IOSVendorSystem.overrideApplicationState(.background)
        let configuration = Configuration(
            apiKey: "test", instanceName: UUID().uuidString,
            storageProvider: storageMem, identifyStorageProvider: interceptStorageMem,
            autocapture: [.appLifecycles, .sessions],
            offline: NetworkConnectivityCheckerPlugin.Disabled,
            enableAutoCaptureRemoteConfig: false, httpClient: RemoteConfigMockServer()
        )
        let amplitude = Amplitude(configuration: configuration)
        amplitude.waitForTrackingQueue()
        let laterTimestamp = Int64(Date().timeIntervalSince1970 * 1000) + Int64(configuration.minTimeBetweenSessionsMillis * 2)

        amplitude.trackingQueue.suspend()
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        amplitude.track(event: BaseEvent(timestamp: laterTimestamp, eventType: "after foreground"))
        amplitude.trackingQueue.resume()
        amplitude.waitForTrackingQueue()
        amplitude.waitForTrackingQueue()

        let events = storageMem.events()
        XCTAssertEqual(events.map(\.eventType), [Constants.AMP_SESSION_START_EVENT,
                                                Constants.AMP_APPLICATION_INSTALLED_EVENT,
                                                Constants.AMP_APPLICATION_OPENED_EVENT,
                                                "after foreground"])
        let sessionId = try XCTUnwrap(events.first?.sessionId)
        XCTAssertLessThan(sessionId, laterTimestamp, "Foregrounding establishes the session before the subsequent event")
        XCTAssertEqual(events.last?.sessionId, sessionId, "Foreground events keep the session despite a long gap")
    }

    func testBackgroundPrecedesTrackingWhileQueueIsBlocked() {
        IOSVendorSystem.overrideApplicationState(.active)
        let configuration = Configuration(
            apiKey: "test", instanceName: UUID().uuidString,
            storageProvider: storageMem, identifyStorageProvider: interceptStorageMem,
            autocapture: [.appLifecycles, .sessions],
            offline: NetworkConnectivityCheckerPlugin.Disabled,
            enableAutoCaptureRemoteConfig: false, httpClient: RemoteConfigMockServer()
        )
        configuration.flushEventsOnClose = false
        let amplitude = Amplitude(configuration: configuration)
        waitForStartupEvents(amplitude)
        let initialEventCount = storageMem.events().count
        let laterTimestamp = Int64(Date().timeIntervalSince1970 * 1000) + Int64(configuration.minTimeBetweenSessionsMillis * 2)

        amplitude.trackingQueue.suspend()
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        amplitude.track(event: BaseEvent(timestamp: laterTimestamp, eventType: "after background"))
        amplitude.trackingQueue.resume()
        amplitude.waitForTrackingQueue()
        amplitude.waitForTrackingQueue()

        let events = Array(storageMem.events().dropFirst(initialEventCount))
        XCTAssertEqual(events.map(\.eventType), [Constants.AMP_APPLICATION_BACKGROUNDED_EVENT,
                                                Constants.AMP_SESSION_END_EVENT,
                                                Constants.AMP_SESSION_START_EVENT,
                                                "after background"])
        XCTAssertEqual(events.last?.sessionId, laterTimestamp, "Background events respect the session timeout")
    }

    func testBackgroundLaunchDefersInstallUntilForegroundAndBeforeOpened() {
        IOSVendorSystem.overrideApplicationState(.background)
        let amplitude = Amplitude(configuration: lifecycleConfiguration())
        amplitude.waitForTrackingQueue()

        amplitude.trackingQueue.suspend()
        NotificationCenter.default.post(name: UIApplication.didFinishLaunchingNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        amplitude.trackingQueue.resume()
        amplitude.waitForTrackingQueue()
        amplitude.waitForTrackingQueue()

        XCTAssertEqual(storageMem.events().map(\.eventType), [Constants.AMP_SESSION_START_EVENT,
                                                             Constants.AMP_APPLICATION_INSTALLED_EVENT,
                                                             Constants.AMP_APPLICATION_OPENED_EVENT])
    }

    func testInitialActivationDefersIdentityCaptureAndEventGeneration() {
        IOSVendorSystem.overrideApplicationState(.inactive)
        let amplitude = Amplitude(configuration: lifecycleConfiguration())
        amplitude.waitForTrackingQueue()
        amplitude.setUserId(userId: "before activation")

        amplitude.trackingQueue.suspend()
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        amplitude.setUserId(userId: "after activation")
        amplitude.track(eventType: "queued during activation")
        amplitude.trackingQueue.resume()
        amplitude.waitForTrackingQueue()
        amplitude.waitForTrackingQueue()

        let events = storageMem.events()
        XCTAssertEqual(events.map(\.eventType), [Constants.AMP_SESSION_START_EVENT,
                                                Constants.AMP_APPLICATION_INSTALLED_EVENT,
                                                Constants.AMP_APPLICATION_OPENED_EVENT,
                                                "queued during activation"])
        XCTAssertTrue(events.allSatisfy { $0.userId == "after activation" })
    }

    func testInitialActivationReadsOptOutWhenTrackingRuns() {
        IOSVendorSystem.overrideApplicationState(.inactive)
        let config = lifecycleConfiguration()
        let amplitude = Amplitude(configuration: config)
        amplitude.waitForTrackingQueue()

        amplitude.trackingQueue.suspend()
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        config.optOut = true
        amplitude.trackingQueue.resume()
        amplitude.waitForTrackingQueue()
        amplitude.waitForTrackingQueue()

        XCTAssertTrue(storageMem.events().isEmpty)
    }

    func testInitialActivationReadsAutocaptureWhenTrackingRuns() {
        IOSVendorSystem.overrideApplicationState(.inactive)
        let amplitude = Amplitude(configuration: lifecycleConfiguration())
        amplitude.waitForTrackingQueue()

        amplitude.trackingQueue.suspend()
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        amplitude.autocaptureManager.handleRemoteConfig(["appLifecycles": false])
        amplitude.trackingQueue.resume()
        amplitude.waitForTrackingQueue()
        amplitude.waitForTrackingQueue()

        XCTAssertEqual(storageMem.events().map(\.eventType), [Constants.AMP_SESSION_START_EVENT])
    }

    func testActiveInitializationDefersVersionStorageAccess() {
        class ObservingStorage: FakeInMemoryStorage {
            var onBuildRead: (() -> Void)?
            override func read<T>(key: StorageKey) -> T? {
                if key == .APP_BUILD { onBuildRead?() }
                return super.read(key: key)
            }
        }
        IOSVendorSystem.overrideApplicationState(.active)
        let storage = ObservingStorage()
        let callerQueue = DispatchQueue(label: "lifecycle-initialization-caller")
        let callerKey = DispatchSpecificKey<Bool>()
        callerQueue.setSpecific(key: callerKey, value: true)
        let readBuild = expectation(description: "version storage accessed off the initialization thread")
        storage.onBuildRead = {
            XCTAssertNil(DispatchQueue.getSpecific(key: callerKey))
            readBuild.fulfill()
        }
        let config = lifecycleConfiguration(storage: storage)
        let amplitude = callerQueue.sync { Amplitude(configuration: config) }
        wait(for: [readBuild], timeout: 10)
        amplitude.waitForTrackingQueue()
        amplitude.waitForTrackingQueue()
    }

    func testNotificationsAreObservedDuringContextPluginSetup() {
        IOSVendorSystem.overrideApplicationState(.background)
        var postedDuringSetup = false
        let logger = ObjCLoggerProviderWrapper(logLevel: .warn) { _, message in
            guard message.hasPrefix("Configured deviceId") else { return }
            postedDuringSetup = true
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        }
        let config = lifecycleConfiguration()
        config.loggerProvider = logger
        // ContextPlugin warns about this configured ID during setup, after lifecycle setup.
        config.deviceId = "00000000-0000-0000-0000-000000000000"
        let amplitude = Amplitude(configuration: config)
        amplitude.waitForTrackingQueue()
        amplitude.waitForTrackingQueue()

        XCTAssertTrue(postedDuringSetup)
        XCTAssertEqual(storageMem.events().map(\.eventType), [Constants.AMP_SESSION_START_EVENT,
                                                             Constants.AMP_APPLICATION_INSTALLED_EVENT,
                                                             Constants.AMP_APPLICATION_OPENED_EVENT,
                                                             Constants.AMP_APPLICATION_BACKGROUNDED_EVENT])
    }

    private func lifecycleConfiguration(storage: FakeInMemoryStorage? = nil) -> Configuration {
        Configuration(apiKey: "test", instanceName: UUID().uuidString,
                      storageProvider: storage ?? storageMem, identifyStorageProvider: interceptStorageMem,
                      flushEventsOnClose: false, autocapture: [.appLifecycles, .sessions],
                      offline: NetworkConnectivityCheckerPlugin.Disabled,
                      enableAutoCaptureRemoteConfig: false, httpClient: RemoteConfigMockServer())
    }

    func testInitialActivationPreservesLifecycleEventOrder() {
        for appState in [UIApplication.State.active, .inactive] {
            IOSVendorSystem.overrideApplicationState(appState)
            let storage = FakeInMemoryStorage()
            let configuration = Configuration(
                apiKey: "test", instanceName: UUID().uuidString,
                storageProvider: storage, identifyStorageProvider: FakeInMemoryStorage(),
                autocapture: [.appLifecycles, .sessions],
                offline: NetworkConnectivityCheckerPlugin.Disabled,
                enableAutoCaptureRemoteConfig: false, userId: "test-user", deviceId: "test-device",
                httpClient: RemoteConfigMockServer()
            )
            let amplitude = Amplitude(configuration: configuration)
            if appState == .inactive {
                NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            }
            waitForStartupEvents(amplitude)

            let events = storage.events()
            XCTAssertEqual(events.map(\.eventType), [Constants.AMP_SESSION_START_EVENT,
                                                    Constants.AMP_APPLICATION_INSTALLED_EVENT,
                                                    Constants.AMP_APPLICATION_OPENED_EVENT])
            for event in events {
                XCTAssertEqual(event.userId, "test-user")
                XCTAssertEqual(event.deviceId, "test-device")
            }
        }
    }

    func testIdentifyRightAfterActiveInitShouldNotExtendExpiredSession() throws {
        final class AppBuildAndUserIdGatingStorage: FakeInMemoryStorage {
            let appBuildReadMayFinish = DispatchSemaphore(value: 0)
            let userIdWriteHoldsIdentityLock = DispatchSemaphore(value: 0)
            let userIdWriteMayFinish = DispatchSemaphore(value: 0)

            override func read<T>(key: StorageKey) -> T? {
                if key == .APP_BUILD {
                    _ = appBuildReadMayFinish.wait(timeout: .now() + 10)
                }
                return super.read(key: key)
            }

            override func write(key: StorageKey, value: Any?) throws {
                if key == .USER_ID {
                    userIdWriteHoldsIdentityLock.signal()
                    _ = userIdWriteMayFinish.wait(timeout: .now() + 10)
                }
                try super.write(key: key, value: value)
            }
        }

        final class FirstIdentityChangePausingPlugin: UniversalPlugin {
            let pausedIdentityChange = DispatchSemaphore(value: 0)
            let resumeIdentityChange = DispatchSemaphore(value: 0)
            private let lock = NSLock()
            private var hasPaused = false

            func onIdentityChanged(_ identity: AnalyticsIdentity) {
                let isFirstIdentityChange = lock.withLock {
                    defer { hasPaused = true }
                    return !hasPaused
                }
                guard isFirstIdentityChange else { return }
                pausedIdentityChange.signal()
                _ = resumeIdentityChange.wait(timeout: .now() + 10)
            }
        }

        IOSVendorSystem.overrideApplicationState(.active)
        continueAfterFailure = false
        let info = Bundle.main.infoDictionary
        for attempt in 0..<5 {
            let storage = AppBuildAndUserIdGatingStorage()
            storageMem = storage
            interceptStorageMem = FakeInMemoryStorage()
            try storageMem.write(key: StorageKey.APP_BUILD, value: info?["CFBundleVersion"] as? String)
            try storageMem.write(key: StorageKey.APP_VERSION, value: info?["CFBundleShortVersionString"] as? String)
            try storageMem.write(key: StorageKey.PREVIOUS_SESSION_ID, value: Int64(1))
            try storageMem.write(key: StorageKey.LAST_EVENT_TIME, value: Int64(1))

            let amplitude = Amplitude(configuration: lifecycleConfiguration())
            let identifyPause = FirstIdentityChangePausingPlugin()
            amplitude.add(plugin: identifyPause)
            let callers = DispatchGroup()
            DispatchQueue.global().async(group: callers) {
                amplitude.identify(userProperties: ["plan": "pro"])
            }
            XCTAssertEqual(identifyPause.pausedIdentityChange.wait(timeout: .now() + 10), .success)
            DispatchQueue.global().async(group: callers) {
                amplitude.setUserId(userId: "user")
            }
            XCTAssertEqual(storage.userIdWriteHoldsIdentityLock.wait(timeout: .now() + 10), .success)
            identifyPause.resumeIdentityChange.signal()
            Thread.sleep(forTimeInterval: 0.01)
            storage.appBuildReadMayFinish.signal()
            Thread.sleep(forTimeInterval: 0.01)
            storage.userIdWriteMayFinish.signal()
            callers.wait()
            waitForStartupEvents(amplitude)

            let queuedAndInterceptedEvents = (storageMem.events() + interceptStorageMem.events())
                .filter { $0.eventType != Constants.AMP_SESSION_END_EVENT }
            XCTAssertGreaterThan(amplitude.sessionId, 1, "attempt \(attempt)")
            XCTAssertEqual(Set(queuedAndInterceptedEvents.map(\.eventType)), [Constants.AMP_SESSION_START_EVENT,
                                                                              Constants.AMP_APPLICATION_OPENED_EVENT,
                                                                              Constants.IDENTIFY_EVENT])
            for event in queuedAndInterceptedEvents {
                XCTAssertEqual(event.sessionId, amplitude.sessionId, "attempt \(attempt): \(event.eventType)")
            }
        }
    }

    func testSetIdentityForAutoCapturedEvents() throws {
        let configuration = Configuration(
            apiKey: "api-key",
            storageProvider: storageMem,
            identifyStorageProvider: interceptStorageMem,
            autocapture: .sessions,
            enableAutoCaptureRemoteConfig: false,
            userId: "test-user",
            deviceId: "test-device",
            httpClient: RemoteConfigMockServer()
        )

        // force new session event to fire immediately
        IOSVendorSystem.overrideApplicationState(.active)

        let amplitude = Amplitude(configuration: configuration)
        waitForStartupEvents(amplitude)
        // wait twice for async event generate
        amplitude.waitForTrackingQueue()

        let events = storageMem.events()
        XCTAssertEqual(events.count, 1)
        for event in events {
            XCTAssertEqual(event.userId, "test-user")
            XCTAssertEqual(event.deviceId, "test-device")
        }
    }

    func testTopViewController_rootController() {
        let controller = UIViewController.amp_topViewController(rootViewController)
        XCTAssertEqual(rootViewController, controller)
    }

    func testTopViewController_presentedController() {
        let presentController = UIViewController()
        rootViewController.present(presentController, animated: false)

        let controller = UIViewController.amp_topViewController(rootViewController)
        XCTAssertEqual(presentController, controller)
    }

    func testTopViewController_navigationPushedController() {
        let navigationController = UINavigationController()
        rootViewController.present(navigationController, animated: false)

        let controller = UIViewController()
        navigationController.pushViewController(controller, animated: false)

        XCTAssertEqual(controller, UIViewController.amp_topViewController(rootViewController))
    }

    func testTopViewController_selectedTabBarController() {
        let tabBarController = UITabBarController()
        rootViewController.present(tabBarController, animated: false)

        let controller = UIViewController()
        tabBarController.setViewControllers([UIViewController(), controller, UIViewController()], animated: false)
        tabBarController.selectedIndex = 1

        XCTAssertEqual(controller, UIViewController.amp_topViewController(rootViewController))
    }

    func testTopViewController_firstChildViewController() {
        let containerController = UIViewController()
        rootViewController.present(containerController, animated: false)

        let controller = UIViewController()
        containerController.addChild(controller)
        containerController.addChild(UIViewController())

        XCTAssertEqual(controller, UIViewController.amp_topViewController(rootViewController))
    }

    func getDictionary(_ props: [String: Any?]) -> NSDictionary {
        NSDictionary(dictionary: props as [AnyHashable: Any])
    }
}

private extension XCTestCase {
    /// An already active app is reported from trackingQueue through a main turn, which enqueues the startup events.
    func waitForStartupEvents(_ amplitude: Amplitude) {
        for _ in 0..<2 {
            amplitude.waitForTrackingQueue()
            let mainTurn = expectation(description: "main turn")
            DispatchQueue.main.async { mainTurn.fulfill() }
            wait(for: [mainTurn], timeout: 10)
        }
        amplitude.waitForTrackingQueue()
        amplitude.waitForTrackingQueue()
    }
}

/// Installed, Updated and Opened across launch sequences and SDK creation times.
final class LifecycleTransitionTests: XCTestCase {
    override func tearDown() {
        IOSVendorSystem.overrideApplicationState(nil)
        super.tearDown()
    }

    private func make(_ storage: FakeInMemoryStorage, _ name: String) throws -> Configuration {
        try storage.write(key: .APP_BUILD, value: "old-build")
        try storage.write(key: .APP_VERSION, value: "old-version")
        return Configuration(apiKey: "test", instanceName: name + UUID().uuidString,
                             storageProvider: storage, identifyStorageProvider: FakeInMemoryStorage(),
                             flushEventsOnClose: false, autocapture: [.sessions, .appLifecycles],
                             offline: NetworkConnectivityCheckerPlugin.Disabled,
                             enableAutoCaptureRemoteConfig: false, httpClient: RemoteConfigMockServer())
    }

    private func post(_ name: Notification.Name, state: UIApplication.State) {
        IOSVendorSystem.overrideApplicationState(state)
        NotificationCenter.default.post(name: name, object: nil)
    }

    private func drain(_ a: Amplitude) { waitForStartupEvents(a) }

    private let expectedOpen = [Constants.AMP_SESSION_START_EVENT, Constants.AMP_APPLICATION_UPDATED_EVENT,
                                Constants.AMP_APPLICATION_OPENED_EVENT]

    /// Late init while inactive, activation then backgrounding while tracking is busy.
    func testActivationThenBackgroundWhileTrackingIsBusy() throws {
        IOSVendorSystem.overrideApplicationState(.inactive)
        let storage = FakeInMemoryStorage()
        let config = try make(storage, #function)
        let amplitude = Amplitude(configuration: config)
        drain(amplitude)
        amplitude.trackingQueue.suspend()
        post(UIApplication.didBecomeActiveNotification, state: .active)
        amplitude.track(eventType: "caller_event")
        post(UIApplication.didEnterBackgroundNotification, state: .background)
        amplitude.trackingQueue.resume()
        drain(amplitude)
        XCTAssertEqual(storage.events().map(\.eventType),
                       expectedOpen + ["caller_event", Constants.AMP_APPLICATION_BACKGROUNDED_EVENT])
        let before = amplitude.getSessionId()
        let later = Int64(Date().timeIntervalSince1970 * 1000) + Int64(config.minTimeBetweenSessionsMillis * 2)
        amplitude.track(event: BaseEvent(timestamp: later, eventType: "much later in background"))
        drain(amplitude)
        XCTAssertNotEqual(amplitude.getSessionId(), before, "inForeground is stuck after backgrounding")
    }

    /// Runs `body` while the SDK is being created off main, after lifecycle observation started and before the
    /// device id exists. Main is blocked meanwhile, so blocks queued on it have not run yet.
    private func createOffMain(_ config: Configuration, body: @escaping () -> Void) -> Amplitude {
        var amplitude: Amplitude!
        let done = expectation(description: "init")
        let reached = DispatchSemaphore(value: 0), proceed = DispatchSemaphore(value: 0)
        // ContextPlugin asks for this just before it generates the device id, without holding any lock.
        let options = PausingOptions()
        options.onIDFV = { reached.signal(); proceed.wait() }
        config.trackingOptions = options
        DispatchQueue.global().async { amplitude = Amplitude(configuration: config); done.fulfill() }
        reached.wait()
        body()
        proceed.signal()
        wait(for: [done], timeout: 10)
        drain(amplitude)
        return amplitude
    }

    private final class PausingOptions: TrackingOptions {
        var onIDFV: (() -> Void)?
        override func shouldTrackIDFV() -> Bool {
            if let hook = onIDFV { onIDFV = nil; hook() }
            return super.shouldTrackIDFV()
        }
    }

    /// fresh install, foreground arrives before the device id is generated.
    func testForegroundBeforeDeviceIdExistsKeepsEvents() throws {
        IOSVendorSystem.overrideApplicationState(.background)
        let storage = FakeInMemoryStorage()
        let config = try make(storage, #function)
        let amplitude = createOffMain(config) {
            self.post(UIApplication.willEnterForegroundNotification, state: .inactive)
            self.post(UIApplication.didBecomeActiveNotification, state: .active)
        }
        XCTAssertNotNil(amplitude.getDeviceId())
        let events = storage.events()
        XCTAssertEqual(events.map(\.eventType), expectedOpen)
        XCTAssertTrue(events.allSatisfy { $0.deviceId != nil })
    }

    /// the app backgrounds while main has not had a turn since the SDK creation started.
    func testBackgroundWhileMainIsBusyIsNotMissed() throws {
        IOSVendorSystem.overrideApplicationState(.active)
        let storage = FakeInMemoryStorage()
        let config = try make(storage, #function)
        config.userId = "user" // the device id does not exist yet
        let amplitude = createOffMain(config) {
            self.post(UIApplication.didEnterBackgroundNotification, state: .background)
        }
        // The opening ended before it could be reported. The update stays pending for the next one.
        XCTAssertEqual(storage.events().map(\.eventType),
                       [Constants.AMP_SESSION_START_EVENT, Constants.AMP_APPLICATION_BACKGROUNDED_EVENT])
        let pipeline = amplitude.plugins(type: AmplitudeDestinationPlugin.self)[0].pipeline!
        pipeline.httpClient.callbackQueue.sync {}
#if targetEnvironment(macCatalyst)
        XCTAssertEqual(pipeline.flushTimer?.isRunning, true)
#else
        XCTAssertEqual(pipeline.flushTimer?.isRunning, false, "timer keeps running in the background")
#endif
        let before = amplitude.getSessionId()
        let later = Int64(Date().timeIntervalSince1970 * 1000) + Int64(config.minTimeBetweenSessionsMillis * 2)
        amplitude.track(event: BaseEvent(timestamp: later, eventType: "much later in background"))
        drain(amplitude)
        XCTAssertNotEqual(amplitude.getSessionId(), before, "inForeground is stuck after backgrounding")
        post(UIApplication.willEnterForegroundNotification, state: .background)
        drain(amplitude)
        XCTAssertEqual(storage.events().suffix(2).map(\.eventType),
                       [Constants.AMP_APPLICATION_UPDATED_EVENT, Constants.AMP_APPLICATION_OPENED_EVENT])
    }

    /// non-scene app launched in the background, then opened by the user.
    func testBackgroundLaunchThenOpenWithoutScenes() throws {
        IOSVendorSystem.overrideApplicationState(.background)
        let storage = FakeInMemoryStorage()
        let amplitude = Amplitude(configuration: try make(storage, #function))
        post(UIApplication.didFinishLaunchingNotification, state: .background)
        drain(amplitude)
        XCTAssertEqual(storage.events().map(\.eventType), [], "a background launch must not emit anything")
        XCTAssertEqual(storage.read(key: .APP_BUILD) as String?, "old-build")
        post(UIApplication.willEnterForegroundNotification, state: .background)
        post(UIApplication.didBecomeActiveNotification, state: .active)
        drain(amplitude)
        XCTAssertEqual(storage.events().map(\.eventType), expectedOpen)
    }

    /// scene app cold launch. UIKit reports .background at launch even though the user opened the app.
    func testColdLaunchWithScenes() throws {
        IOSVendorSystem.overrideApplicationState(.background)
        let storage = FakeInMemoryStorage()
        let amplitude = Amplitude(configuration: try make(storage, #function))
        post(UIApplication.didFinishLaunchingNotification, state: .background)
        post(UIApplication.willEnterForegroundNotification, state: .inactive)
        post(UIApplication.didBecomeActiveNotification, state: .active)
        drain(amplitude)
        XCTAssertEqual(storage.events().map(\.eventType), expectedOpen)
    }

    /// pre-scene cold launch.
    func testColdLaunchWithoutScenes() throws {
        IOSVendorSystem.overrideApplicationState(.inactive)
        let storage = FakeInMemoryStorage()
        let amplitude = Amplitude(configuration: try make(storage, #function))
        post(UIApplication.didFinishLaunchingNotification, state: .inactive)
        post(UIApplication.didBecomeActiveNotification, state: .active)
        drain(amplitude)
        XCTAssertEqual(storage.events().map(\.eventType), expectedOpen)
    }

    /// What the host does right after creating the SDK in an active app applies to the startup events.
    func testHostCodeRightAfterCreationAppliesToStartupEvents() throws {
        for createsOnMain in [true, false] {
            IOSVendorSystem.overrideApplicationState(.active)
            let storage = FakeInMemoryStorage()
            let config = try make(storage, #function)
            var amplitude: Amplitude!
            let create = {
                amplitude = Amplitude(configuration: config)
                amplitude.setUserId(userId: "user")
                amplitude.setSessionId(timestamp: 5_000_000_000_000)
                amplitude.track(eventType: "host_event")
            }
            if createsOnMain {
                create()
            } else {
                // Main gets a turn while the SDK is being created, then stays busy until the host is done.
                let created = DispatchSemaphore(value: 0)
                let turnDuringCreation = expectation(description: "main turn during creation")
                let options = PausingOptions()
                options.onIDFV = { DispatchQueue.main.sync { turnDuringCreation.fulfill() } }
                config.trackingOptions = options
                DispatchQueue.global().async { create(); created.signal() }
                wait(for: [turnDuringCreation], timeout: 10)
                created.wait()
            }
            drain(amplitude)
            let events = storage.events()
            XCTAssertEqual(events.map(\.eventType), [Constants.AMP_SESSION_START_EVENT, "host_event",
                                                    Constants.AMP_APPLICATION_UPDATED_EVENT,
                                                    Constants.AMP_APPLICATION_OPENED_EVENT])
            XCTAssertTrue(events.allSatisfy { $0.sessionId == 5_000_000_000_000 && $0.userId == "user" })
        }
    }

    func testOpenedIsNotSentForAnOpeningWhileOptedOut() throws {
        IOSVendorSystem.overrideApplicationState(.background)
        let storage = FakeInMemoryStorage()
        let config = try make(storage, #function)
        config.optOut = true
        let amplitude = Amplitude(configuration: config)
        drain(amplitude)
        amplitude.trackingQueue.suspend()
        post(UIApplication.willEnterForegroundNotification, state: .background)
        config.optOut = false
        amplitude.trackingQueue.resume()
        drain(amplitude)
        XCTAssertFalse(storage.events().contains { $0.eventType == Constants.AMP_APPLICATION_OPENED_EVENT })
    }

    /// Identity stays locked while it is written to storage, which may in turn wait for main.
    func testActivationDoesNotWaitForIdentityWrites() throws {
        final class BlockingStorage: FakeInMemoryStorage {
            var onUserIdWrite: (() -> Void)?
            override func write(key: StorageKey, value: Any?) throws {
                if key == .USER_ID { onUserIdWrite?() }
                try super.write(key: key, value: value)
            }
        }
        IOSVendorSystem.overrideApplicationState(.inactive)
        let storage = BlockingStorage()
        let amplitude = Amplitude(configuration: try make(storage, #function))
        drain(amplitude)
        let writing = DispatchSemaphore(value: 0), activated = DispatchSemaphore(value: 0)
        let written = expectation(description: "user id written")
        storage.onUserIdWrite = {
            writing.signal()
            XCTAssertEqual(activated.wait(timeout: .now() + 2), .success, "activation is waiting for the identity write")
        }
        DispatchQueue.global().async { amplitude.setUserId(userId: "user"); written.fulfill() }
        writing.wait()
        post(UIApplication.didBecomeActiveNotification, state: .active)
        activated.signal()
        wait(for: [written], timeout: 10)
        drain(amplitude)
        XCTAssertEqual(storage.events().map(\.eventType), expectedOpen)
    }
}
#endif
