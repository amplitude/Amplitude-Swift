import Foundation

/// Orders analytics lifecycle work before the existing session and event APIs enqueue processing.
internal final class ApplicationLifecyclePlugin: UtilityPlugin, ApplicationLifecycleObserver {
    // App lifecycle autocapture is currently supported on UIKit platforms.
    private var utils: DefaultEventUtils?

    override func setup(amplitude: Amplitude) {
        super.setup(amplitude: amplitude)
#if (os(iOS) || os(tvOS) || os(visionOS) || targetEnvironment(macCatalyst)) && !AMPLITUDE_DISABLE_UIKIT
        utils = DefaultEventUtils(amplitude: amplitude)
#endif
        amplitude.appLifecycle.addObserver(self)
        // Observe transitions and capture initial state before setting up UI autocapture.
        amplitude.appLifecycle.start()

#if (os(iOS) || os(tvOS) || os(visionOS) || targetEnvironment(macCatalyst)) && !AMPLITUDE_DISABLE_UIKIT
        updateAutocaptureSetup()
        amplitude.autocaptureManager.onChange { [weak self] _ in
            self?.updateAutocaptureSetup()
        }
#endif
    }

    func applicationDidFinishLaunching() {
        guard let amplitude else { return }
        let identity = amplitude.identity
        amplitude.trackingQueue.async { [self] in
            utils?.trackAppUpdatedInstalledEvent(observedIdentity: identity)
        }
    }

    func applicationDidBecomeActive(launch: Bool) {
        guard let amplitude else { return }
        let identity = amplitude.identity
        let properties = openedProperties(amplitude)
        // Keep the existing startup session timestamp and queue ordering.
        amplitude.trackingQueue.async { [self, weak amplitude] in
            if launch {
                utils?.trackAppUpdatedInstalledEvent(observedIdentity: identity)
            }
            amplitude?.onEnterForeground(timestamp: Int64(Date().timeIntervalSince1970 * 1000),
                                         observedIdentity: identity)
            utils?.trackAppOpenedEvent(observedIdentity: identity, properties: properties)
        }
    }

    func applicationWillEnterForeground(timestamp: Int64, fromBackground: Bool) {
        guard let amplitude else { return }
        let identity = amplitude.identity
        let properties = openedProperties(amplitude)
        amplitude.onEnterForeground(timestamp: timestamp, observedIdentity: identity)
        utils?.trackAppOpenedEvent(fromBackground: fromBackground, observedIdentity: identity, properties: properties)
    }

    private func openedProperties(_ amplitude: Amplitude) -> [String: Any] {
        guard amplitude.autocaptureManager.isEnabled(.appLifecycles) else { return [:] }
        return amplitude.configuration.applicationOpenedProperties?() ?? [:]
    }

    func applicationDidEnterBackground(timestamp: Int64) {
        guard let amplitude else { return }
        amplitude.onExitForeground(timestamp: timestamp)
        utils?.trackAppBackgroundedEvent()
        if amplitude.configuration.flushEventsOnClose {
            amplitude.flush()
        }
    }

#if (os(iOS) || os(tvOS) || os(visionOS) || targetEnvironment(macCatalyst)) && !AMPLITUDE_DISABLE_UIKIT
    private func updateAutocaptureSetup() {
        guard let amplitude else { return }
        let manager = amplitude.autocaptureManager

        if manager.isEnabled(.screenViews) {
            UIKitScreenViews.register(amplitude)
        } else {
            UIKitScreenViews.unregister(amplitude)
        }

        // Register UIKitElementInteractions if either element interactions or frustration interactions is enabled
        let needsElementInteractions = manager.isEnabled(.elementInteractions) || manager.isEnabled(.frustrationInteractions)
        if needsElementInteractions {
            UIKitElementInteractions.register(amplitude)
        } else {
            UIKitElementInteractions.unregister(amplitude)
        }
    }

    override func teardown() {
        super.teardown()

        if let amplitude {
            UIKitScreenViews.unregister(amplitude)
            UIKitElementInteractions.unregister(amplitude)
        }
    }
#endif
}
