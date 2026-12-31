import Foundation

/// Orders analytics lifecycle work before the existing session and event APIs enqueue processing.
internal final class ApplicationLifecyclePlugin: UtilityPlugin, ApplicationLifecycleObserver {
    // App lifecycle autocapture is currently supported on UIKit platforms.
    private var utils: DefaultEventUtils?
    private var didCheckAppVersion = false // trackingQueue only

    override func setup(amplitude: Amplitude) {
        super.setup(amplitude: amplitude)
#if (os(iOS) || os(tvOS) || os(visionOS) || targetEnvironment(macCatalyst)) && !AMPLITUDE_DISABLE_UIKIT
        utils = DefaultEventUtils(amplitude: amplitude)
#endif
        amplitude.appLifecycle.addObserver(self)
        // Observe transitions before setting up UI autocapture.
        amplitude.appLifecycle.start()
        // The app may already be active. Report that only after the SDK is created (trackingQueue is suspended until
        // then) and the current main turn is over, so what the host sets right after creating the SDK applies first.
        amplitude.trackingQueue.async { [weak amplitude] in
            DispatchQueue.main.async { amplitude?.appLifecycle.reportCurrentState() }
        }

#if (os(iOS) || os(tvOS) || os(visionOS) || targetEnvironment(macCatalyst)) && !AMPLITUDE_DISABLE_UIKIT
        updateAutocaptureSetup()
        amplitude.autocaptureManager.onChange { [weak self] _ in
            self?.updateAutocaptureSetup()
        }
#endif
    }

    /// The only place that emits Installed, Updated and Opened: they describe the user opening the app, and a launch
    /// may never reach the foreground.
    func applicationDidEnterForeground(_ transition: ForegroundTransition) {
        guard let amplitude else { return }
        // Do not read the identity here for an activation: it is locked during storage writes, and waiting for them at
        // launch can deadlock main. A new install also has no device id while the SDK is being created. Tracking reads
        // the identity in both cases.
        var identity = transition.viaActivation ? nil : amplitude.identity
        if identity?.deviceId == nil { identity = nil }
        let skipsOpened = !transition.viaActivation && amplitude.configuration.optOut
        amplitude.onEnterForeground(timestamp: transition.timestamp, identity: identity) { [self] in
            [makeAppUpdatedInstalledEventOnce(),
             skipsOpened ? nil : utils?.makeAppOpenedEvent(fromBackground: transition.fromBackground)]
                .compactMap { $0 }
        }
    }

    private func makeAppUpdatedInstalledEventOnce() -> BaseEvent? {
        guard !didCheckAppVersion else { return nil }
        didCheckAppVersion = true
        return utils?.makeAppUpdatedInstalledEvent()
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
