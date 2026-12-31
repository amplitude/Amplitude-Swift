#if (os(iOS) || os(tvOS) || os(visionOS) || targetEnvironment(macCatalyst)) && !AMPLITUDE_DISABLE_UIKIT

import Foundation
import UIKit

/// Turns UIKit notifications into foreground and background transitions. Launching is not one of them: a launch
/// may never reach the foreground, and scene-based apps report `.background` at launch even when the user opens them.
class IOSLifecycleMonitor: ApplicationLifecycle {
    override func startObserving() {
        // Register right away so no transition is missed, background first so that one cannot be left unpaired.
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(applicationDidEnterBackground(notification:)),
                                               name: UIApplication.didEnterBackgroundNotification,
                                               object: nil)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(applicationDidBecomeActive(notification:)),
                                               name: UIApplication.didBecomeActiveNotification,
                                               object: nil)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(applicationWillEnterForeground(notification:)),
                                               name: UIApplication.willEnterForegroundNotification,
                                               object: nil)
    }

    override func reportCurrentState() {
        if IOSVendorSystem.applicationState == .active {
            becomeActive()
        }
    }

    @objc
    private func applicationDidBecomeActive(notification: Notification) {
        becomeActive()
    }

    @objc
    private func applicationWillEnterForeground(notification: Notification) {
        enterForeground(fromBackground: IOSVendorSystem.applicationState == .background)
    }

    @objc
    private func applicationDidEnterBackground(notification: Notification) {
        enterBackground()
    }
}

#endif
