import Foundation

public class DefaultEventUtils {

    private static let lock = NSLock()
    private static var instanceNamesThatSentAppUpdatedInstalled: Set<String> = []

    private weak var amplitude: Amplitude?

    private var trackAppLifecycles: Bool {
        amplitude?.autocaptureManager.isEnabled(.appLifecycles) ?? false
    }

    public init(amplitude: Amplitude) {
        self.amplitude = amplitude
    }

    public func trackAppUpdatedInstalledEvent() {
        guard let event = makeAppUpdatedInstalledEvent() else { return }
        amplitude?.track(event: event)
    }

    /// Records the current app version and returns Installed or Updated if it changed. Accesses storage.
    func makeAppUpdatedInstalledEvent() -> BaseEvent? {
        guard let amplitude = amplitude else {
            return nil
        }

        let info = Bundle.main.infoDictionary
        let currentBuild = info?["CFBundleVersion"] as? String
        let currentVersion = info?["CFBundleShortVersionString"] as? String
        let previousBuild: String? = amplitude.storage.read(key: StorageKey.APP_BUILD)
        let previousVersion: String? = amplitude.storage.read(key: StorageKey.APP_VERSION)

        if currentBuild != previousBuild {
            try? amplitude.storage.write(key: StorageKey.APP_BUILD, value: currentBuild)
        }
        if currentVersion != previousVersion {
            try? amplitude.storage.write(key: StorageKey.APP_VERSION, value: currentVersion)
        }

        guard trackAppLifecycles else {
            return nil
        }

        // Only send one app installed / updated event per instance name, no matter how many times we are
        // reinitialized
        let instanceName = amplitude.configuration.instanceName
        let shouldSendAppInstalled = Self.lock.withLock {
            if !Self.instanceNamesThatSentAppUpdatedInstalled.contains(instanceName) {
                Self.instanceNamesThatSentAppUpdatedInstalled.insert(instanceName)
                return true
            }
            return false
        }

        guard shouldSendAppInstalled else {
            return nil
        }

        if previousBuild == nil || previousVersion == nil {
            return BaseEvent(eventType: Constants.AMP_APPLICATION_INSTALLED_EVENT, eventProperties: [
                Constants.AMP_APP_BUILD_PROPERTY: currentBuild ?? "",
                Constants.AMP_APP_VERSION_PROPERTY: currentVersion ?? "",
            ])
        } else if currentBuild != previousBuild || currentVersion != previousVersion {
            return BaseEvent(eventType: Constants.AMP_APPLICATION_UPDATED_EVENT, eventProperties: [
                Constants.AMP_APP_BUILD_PROPERTY: currentBuild ?? "",
                Constants.AMP_APP_VERSION_PROPERTY: currentVersion ?? "",
                Constants.AMP_APP_PREVIOUS_BUILD_PROPERTY: previousBuild ?? "",
                Constants.AMP_APP_PREVIOUS_VERSION_PROPERTY: previousVersion ?? "",
            ])
        }
        return nil
    }

    func trackAppBackgroundedEvent() {
        guard let amplitude, trackAppLifecycles else { return }
        amplitude.track(eventType: Constants.AMP_APPLICATION_BACKGROUNDED_EVENT)
    }

    func makeAppOpenedEvent(fromBackground: Bool) -> BaseEvent? {
        guard trackAppLifecycles else {
            return nil
        }

        let info = Bundle.main.infoDictionary
        let currentBuild = info?["CFBundleVersion"] as? String
        let currentVersion = info?["CFBundleShortVersionString"] as? String
        return BaseEvent(eventType: Constants.AMP_APPLICATION_OPENED_EVENT, eventProperties: [
            Constants.AMP_APP_BUILD_PROPERTY: currentBuild ?? "",
            Constants.AMP_APP_VERSION_PROPERTY: currentVersion ?? "",
            Constants.AMP_APP_FROM_BACKGROUND_PROPERTY: fromBackground,
        ])
    }

}
